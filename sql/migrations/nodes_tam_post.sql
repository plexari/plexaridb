-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- nodes_tam_post.sql -- after the bundle and the runtime modules: the access
-- method, the by-id index, the reference rule's triggers, nothing left that
-- depends on the heap, a sample of the heap's rows read back through the
-- store, and statistics.
SET search_path = plexaridb, public, pg_catalog;
ANALYZE pdb_nodes;
-- The functions declared RETURNS SETOF pdb_nodes were dropped before the
-- rename and re-created by the modules against the new table: restore
-- their extension membership, and refuse one that still returns the
-- heap's row type (it would block the heap's drop).
DO $$
DECLARE
    r      record;
    v_heap text;
BEGIN
    FOR r IN
        SELECT p.oid::regprocedure AS sig
          FROM pg_proc p
         WHERE p.pronamespace = (SELECT c.relnamespace FROM pg_class c WHERE c.oid = 'pdb_nodes'::regclass)
           AND p.prorettype = (SELECT c.reltype FROM pg_class c WHERE c.oid = 'pdb_nodes'::regclass)
           AND NOT EXISTS (SELECT 1 FROM pg_depend d
                            WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                              AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e')
    LOOP
        EXECUTE format('ALTER EXTENSION plexaridb ADD FUNCTION %s', r.sig);
    END LOOP;
    -- The views that read those functions went with them and came back
    -- from the bundle outside the extension: they join it again too.
    FOR r IN
        SELECT DISTINCT c.oid::regclass AS view_name
          FROM pg_proc p
          JOIN pg_depend d ON d.refclassid = 'pg_proc'::regclass AND d.refobjid = p.oid
                          AND d.classid = 'pg_rewrite'::regclass
          JOIN pg_rewrite w ON w.oid = d.objid
          JOIN pg_class c ON c.oid = w.ev_class AND c.relkind = 'v'
         WHERE p.pronamespace = (SELECT n.relnamespace FROM pg_class n WHERE n.oid = 'pdb_nodes'::regclass)
           AND p.prorettype = (SELECT n.reltype FROM pg_class n WHERE n.oid = 'pdb_nodes'::regclass)
           AND c.relnamespace = p.pronamespace
           AND NOT EXISTS (SELECT 1 FROM pg_depend e
                            WHERE e.classid = 'pg_class'::regclass AND e.objid = c.oid
                              AND e.refclassid = 'pg_extension'::regclass AND e.deptype = 'e')
    LOOP
        EXECUTE format('ALTER EXTENSION plexaridb ADD VIEW %s', r.view_name);
    END LOOP;
    IF to_regclass('pdb_nodes_heap') IS NOT NULL THEN
        SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_heap
          FROM pg_proc p
         WHERE p.prorettype = (SELECT c.reltype FROM pg_class c WHERE c.oid = 'pdb_nodes_heap'::regclass);
        IF v_heap IS NOT NULL THEN
            RAISE EXCEPTION 'nodes_tam_post: still returning the heap''s row type: %', v_heap
                USING HINT = 'Drop each (ALTER EXTENSION plexaridb DROP FUNCTION first) and re-create it from its module.';
        END IF;
    END IF;
END $$;
DO $$
DECLARE
    v_am      text;
    v_missing text[] := ARRAY[]::text[];
    v_trg     text;
    v_deps    text;
    n_bad     bigint;
    n_sample  bigint;
    v_percent real;
BEGIN
    SELECT am.amname INTO v_am
      FROM pg_class c JOIN pg_am am ON am.oid = c.relam
     WHERE c.oid = 'pdb_nodes'::regclass;
    IF v_am IS DISTINCT FROM 'pdb_graph_am' THEN
        RAISE EXCEPTION 'nodes_tam_post: pdb_nodes is on access method % (expected pdb_graph_am)', v_am;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                    WHERE i.indrelid = 'plexaridb.pdb_nodes'::regclass
                      AND c.relname = 'pdb_nodes_pkey') THEN
        v_missing := v_missing || 'index pdb_nodes_pkey';
    END IF;
    FOREACH v_trg IN ARRAY ARRAY['pdb_nodes_truncate_invalidate', 'pdb_nodes_ref_core_del',
                                 'pdb_nodes_ref_core_trunc',
                                 'pdb_label_counts_ins', 'pdb_store_node_epoch_ins']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                        WHERE t.tgrelid = 'pdb_nodes'::regclass
                          AND t.tgname = v_trg AND NOT t.tgisinternal) THEN
            v_missing := v_missing || ('trigger ' || v_trg);
        END IF;
    END LOOP;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                    WHERE t.tgrelid = 'pdb_edges_topology'::regclass
                      AND t.tgname = 'pdb_edges_endpoints') THEN
        v_missing := v_missing || 'trigger pdb_edges_endpoints'::text;
    END IF;
    IF array_length(v_missing, 1) IS NOT NULL THEN
        RAISE EXCEPTION 'nodes_tam_post: missing after the bundle: %', array_to_string(v_missing, ', ');
    END IF;
    -- Nothing outside the heap may still depend on it: a view or a policy
    -- the bundle did not re-create would read the old rows, and would go
    -- with the heap when the operator drops it.
    SELECT string_agg(DISTINCT pg_describe_object(d.classid, d.objid, d.objsubid), ', ')
      INTO v_deps
      FROM pg_depend d
     WHERE d.refclassid = 'pg_class'::regclass
       AND d.refobjid = 'pdb_nodes_heap'::regclass
       AND d.deptype = 'n';
    IF v_deps IS NOT NULL THEN
        RAISE EXCEPTION 'nodes_tam_post: still depending on pdb_nodes_heap: %', v_deps
            USING HINT = 'Re-create each against pdb_nodes before dropping the heap.';
    END IF;
    -- Parity by sample: the heap's rows must read back identical through the
    -- store (by id, through the index).  The sample draws whole pages, one in a
    -- hundred: a heap of a few pages would often give none, so the sample
    -- draws from every page of a heap under a hundred pages.  Either way it
    -- stops at five thousand rows.
    v_percent := CASE WHEN pg_relation_size('pdb_nodes_heap'::regclass) < 100 * current_setting('block_size')::bigint
                      THEN 100 ELSE 1 END;
    SELECT count(*), count(*) FILTER (WHERE s.node_id IS NULL
                                         OR s.node_type IS DISTINCT FROM h.node_type
                                         OR s.properties IS DISTINCT FROM h.properties
                                         OR s.node_labels IS DISTINCT FROM h.node_labels
                                         OR s.graph_id IS DISTINCT FROM h.graph_id
                                         OR s.in_default IS DISTINCT FROM h.in_default
                                         OR s.created_at IS DISTINCT FROM h.created_at
                                         OR s.updated_at IS DISTINCT FROM h.updated_at)
      INTO n_sample, n_bad
      FROM (SELECT * FROM pdb_nodes_heap TABLESAMPLE SYSTEM (v_percent) LIMIT 5000) h
      LEFT JOIN pdb_nodes s ON s.node_id = h.node_id;
    IF n_bad > 0 THEN
        RAISE EXCEPTION 'nodes_tam_post: % of % sampled heap rows differ through the store', n_bad, n_sample;
    END IF;
    IF n_sample = 0 AND EXISTS (SELECT 1 FROM pdb_nodes_heap) THEN
        RAISE EXCEPTION 'nodes_tam_post: the parity sample selected no rows; widen TABLESAMPLE';
    END IF;
    RAISE NOTICE 'nodes_tam_post: % sampled heap rows read back identical through the store', n_sample;
END $$;
SELECT substring(pdb_graph_store_info() from 'version=.*') AS store;
