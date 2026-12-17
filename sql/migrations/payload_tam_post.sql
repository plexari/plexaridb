-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- payload_tam_post.sql -- after the bundle and the runtime modules: the
-- access method, the by-id index, the row triggers the bundle re-creates,
-- a sample of the heap's rows read back through the store, and statistics.
SET search_path = plexaridb, public, pg_catalog;
-- Statistics first: the parity sample below joins by id, and a planner
-- without them hashes the whole relation against the sample.
ANALYZE pdb_edge_payload;
DO $$
DECLARE
    v_am      text;
    v_missing text[] := ARRAY[]::text[];
    v_trg     text;
    n_bad     bigint;
    n_sample  bigint;
    v_percent real;
BEGIN
    SELECT am.amname INTO v_am
      FROM pg_class c JOIN pg_am am ON am.oid = c.relam
     WHERE c.oid = 'pdb_edge_payload'::regclass;
    IF v_am IS DISTINCT FROM 'pdb_graph_am' THEN
        RAISE EXCEPTION 'payload_tam_post: pdb_edge_payload is on access method % (expected pdb_graph_am)', v_am;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                    WHERE i.indrelid = 'plexaridb.pdb_edge_payload'::regclass
                      AND c.relname = 'pdb_edge_payload_pkey') THEN
        v_missing := v_missing || 'index pdb_edge_payload_pkey';
    END IF;
    FOREACH v_trg IN ARRAY ARRAY['pdb_store_eprop_epoch_bump', 'pdb_view_track_edge_payload']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                        WHERE t.tgrelid = 'pdb_edge_payload'::regclass
                          AND t.tgname = v_trg AND NOT t.tgisinternal) THEN
            v_missing := v_missing || ('trigger ' || v_trg);
        END IF;
    END LOOP;
    IF array_length(v_missing, 1) IS NOT NULL THEN
        RAISE EXCEPTION 'payload_tam_post: missing after the bundle: %', array_to_string(v_missing, ', ');
    END IF;
    -- Parity by sample: heap rows whose edge exists must read back identical
    -- through the store (by id, through the index).  The sample draws whole pages, one in a
    -- hundred: a heap of a few pages would often give none, so the sample
    -- draws from every page of a heap under a hundred pages.  Either way it
    -- stops at five thousand rows.
    v_percent := CASE WHEN pg_relation_size('pdb_edge_payload_heap'::regclass) < 100 * current_setting('block_size')::bigint
                      THEN 100 ELSE 1 END;
    SELECT count(*), count(*) FILTER (WHERE s.edge_id IS NULL
                                         OR s.properties IS DISTINCT FROM h.properties
                                         OR s.weight IS DISTINCT FROM h.weight)
      INTO n_sample, n_bad
      FROM (SELECT * FROM pdb_edge_payload_heap TABLESAMPLE SYSTEM (v_percent) LIMIT 5000) h
      JOIN pdb_edges_topology t ON t.edge_id = h.edge_id
      LEFT JOIN pdb_edge_payload s ON s.edge_id = h.edge_id;
    IF n_bad > 0 THEN
        RAISE EXCEPTION 'payload_tam_post: % of % sampled heap rows differ through the store', n_bad, n_sample;
    END IF;
    IF n_sample = 0 AND EXISTS (SELECT 1 FROM pdb_edge_payload_heap) THEN
        RAISE EXCEPTION 'payload_tam_post: the parity sample selected no rows; widen TABLESAMPLE';
    END IF;
    RAISE NOTICE 'payload_tam_post: % sampled heap rows read back identical through the store', n_sample;
END $$;
SELECT substring(pdb_graph_store_info() from 'version=.*') AS store;
