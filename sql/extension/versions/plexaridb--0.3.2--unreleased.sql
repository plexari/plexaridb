-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- What ALTER EXTENSION plexaridb UPDATE runs in a database that holds the
-- release named first in this file's name.  It must leave the database with
-- the same objects as a fresh install: a definition here is a copy of the
-- one in sql/extension/ or sql/modules/, and
-- test/tap/t/087_extension_update.pl compares the two catalogs.

-- ============================================================================
-- pdb_nodes_staging goes.  A bulk load could write its nodes to this table,
-- and the next build of the graph store moved them into the graph.  The WAL
-- did not carry that move, so a standby never had the nodes.
--
-- Rows still in the table stop the update, and nothing is changed.  They are
-- not moved here: after an interrupted build the graph can hold a node that
-- also waits, and may have been written since, so its owner has to say which
-- one counts.  The lock keeps a loader out from the look to the drop.
--
-- In a REPEATABLE READ or SERIALIZABLE transaction the count does not see
-- what a loader committed while the lock was waited for.  The update is then
-- refused unless the table's file is empty.
-- ============================================================================
LOCK TABLE pdb_nodes_staging IN ACCESS EXCLUSIVE MODE;

DO $$
DECLARE
    v_rows BIGINT;
BEGIN
    SELECT count(*) INTO v_rows FROM pdb_nodes_staging;
    IF v_rows > 0 THEN
        RAISE EXCEPTION 'PlexariDB cannot be updated while % node(s) wait in pdb_nodes_staging', v_rows
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  DETAIL = 'This release removes the table.  Nothing was changed.',
                  HINT = 'Move the nodes into pdb_nodes and run the update again.  "Updating PlexariDB" in the documentation has the statements.';
    END IF;
    IF current_setting('transaction_isolation') IN ('repeatable read', 'serializable')
       AND pg_relation_size('pdb_nodes_staging') > 0 THEN
        RAISE EXCEPTION 'PlexariDB cannot be updated in a % transaction', current_setting('transaction_isolation')
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  DETAIL = 'It could miss nodes that were just written to pdb_nodes_staging.  Nothing was changed.',
                  HINT = 'Run SET default_transaction_isolation = ''read committed'', then the update again.';
    END IF;
END;
$$;

DROP TABLE pdb_nodes_staging;
DROP FUNCTION pdb_tenant_refuse_statement();

-- Registering the default graph as a topology graph no longer looks there.
CREATE OR REPLACE FUNCTION pdb_mapped_graph_create_topology(
    p_graph_name         TEXT,
    p_source             TEXT,
    p_id_columns         TEXT[],
    p_label              TEXT DEFAULT NULL,
    p_properties_columns TEXT[] DEFAULT NULL
)
RETURNS TABLE(graph_id INTEGER, nodes_synced BIGINT)
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts    TEXT[];
    v_oid      OID;
    v_graph_id INTEGER;
    v_label    TEXT;
    v_synced   BIGINT;
    v_col      TEXT;
    v_key      RECORD;
BEGIN
    v_oid := _pdb_topology_source(p_source);
    v_parts := parse_ident(p_source);

    IF p_id_columns IS NULL OR array_length(p_id_columns, 1) = 0 THEN
        RAISE EXCEPTION 'id_columns must contain at least one column';
    END IF;
    IF array_length(p_id_columns, 1) > 8 THEN
        RAISE EXCEPTION 'a topology graph takes at most 8 key columns';
    END IF;
    FOREACH v_col IN ARRAY p_id_columns LOOP
        IF NOT _pdb_column_exists(v_parts[1], v_parts[2], v_col) THEN
            RAISE EXCEPTION 'Column "%" does not exist on %', v_col, p_source;
        END IF;
    END LOOP;
    IF p_properties_columns IS NOT NULL THEN
        FOREACH v_col IN ARRAY p_properties_columns LOOP
            IF NOT _pdb_column_exists(v_parts[1], v_parts[2], v_col) THEN
                RAISE EXCEPTION 'Properties column "%" does not exist on %', v_col, p_source;
            END IF;
        END LOOP;
    END IF;
    -- A key travels as text, written by the sync and the change log and
    -- cast back by a reader under its own settings, so only a type whose
    -- text every writer spells alike may key a node
    -- (_pdb_mapped_key_type_ok), and a null key names no row.
    SELECT a.attname, a.atttypid::regtype AS typ, a.attnotnull INTO v_key
    FROM pg_attribute a
    WHERE a.attrelid = v_oid AND a.attname = ANY (p_id_columns)
      AND (NOT a.attnotnull OR NOT _pdb_mapped_key_type_ok(a.atttypid))
    LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'key column "%" of "%" cannot key a topology graph: it needs an integer, numeric, text or uuid type and NOT NULL',
            v_key.attname, p_source
            USING ERRCODE = 'invalid_table_definition';
    END IF;

    -- The key finds one row for a node, or a node would have two.
    IF NOT _pdb_mapped_key_unique(v_oid, p_id_columns) THEN
        RAISE EXCEPTION 'a topology graph needs a unique index on the key columns of "%"', p_source
            USING ERRCODE = 'invalid_table_definition';
    END IF;
    PERFORM _pdb_mapped_identity_covers(v_oid, p_id_columns);

    v_label := COALESCE(p_label, upper(left(v_parts[2], 1)) || substr(v_parts[2], 2));
    IF NOT _pdb_topology_label_free(v_label) THEN
        RAISE EXCEPTION 'label "%" has a typed column, an index or a constraint in the store', v_label
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'A topology graph''s values stay in the source table.  Use another label.';
    END IF;

    SELECT g.graph_id INTO v_graph_id FROM pdb_graphs g WHERE g.graph_name = p_graph_name;
    IF v_graph_id IS NULL THEN
        v_graph_id := pdb_create_graph(p_graph_name);
    END IF;
    PERFORM _pdb_mapped_claim_owner(v_graph_id);
    -- The default graph can be a topology graph, which lets the fast paths
    -- that read the store serve it, but then every row in it is a
    -- registration's: a value is read by graph, so a node of its own would
    -- lose its row.  The lock keeps a
    -- writer out until the mapping is in place and the store refuses it.
    IF v_graph_id = 1 THEN
        LOCK TABLE pdb_nodes IN SHARE ROW EXCLUSIVE MODE;
        IF EXISTS (SELECT 1 FROM pdb_nodes n
                    WHERE n.graph_id = 1
                      AND NOT EXISTS (SELECT 1 FROM pdb_mapped_node_map m
                                       WHERE m.graph_id = 1 AND m.node_id = n.node_id
                                         AND m.deleted_at IS NULL)) THEN
            RAISE EXCEPTION 'the default graph holds nodes of its own, and a topology graph''s rows come from its source tables'
                USING ERRCODE = 'feature_not_supported',
                      HINT = 'Register a named graph, or use a database with no graph data.';
        END IF;
    END IF;
    IF EXISTS (
        SELECT 1 FROM pdb_mapped_graph_mappings m
        WHERE m.graph_name = p_graph_name AND m.source_schema = v_parts[1]
          AND m.source_table = v_parts[2] AND m.mapping_type = 'node'
    ) THEN
        RAISE EXCEPTION 'Source % is already registered in mapped graph "%"',
            p_source, p_graph_name;
    END IF;
    PERFORM _pdb_mapped_register_oid(p_graph_name, v_parts[1], v_parts[2]);

    -- A listed property is named once: the anchor reads each column once.
    IF p_properties_columns IS NOT NULL THEN
        p_properties_columns := ARRAY(SELECT c FROM unnest(p_properties_columns) WITH ORDINALITY AS u(c, o)
                                       GROUP BY c ORDER BY min(o));
    END IF;
    INSERT INTO pdb_mapped_graph_mappings
        (graph_name, graph_id, mapping_type, source_schema, source_table,
         id_column, id_columns, label_expr, properties_columns, properties_sources,
         storage, source_oid, key_type, key_types)
    VALUES
        (p_graph_name, v_graph_id, 'node', v_parts[1], v_parts[2],
         p_id_columns[1], p_id_columns, v_label, p_properties_columns, p_properties_columns,
         'topology', v_oid,
         CASE WHEN cardinality(p_id_columns) = 1 THEN
             (SELECT a.atttypid FROM pg_attribute a
               WHERE a.attrelid = v_oid AND a.attname = p_id_columns[1]) END,
         ARRAY(SELECT a.atttypid FROM unnest(p_id_columns) WITH ORDINALITY AS k(c, o)
                 JOIN pg_attribute a ON a.attrelid = v_oid AND a.attname = k.c
                ORDER BY k.o));
    PERFORM _pdb_mapped_anchor_set(v_graph_id, v_parts[1], v_parts[2]);

    SELECT pdb_mapped_graph_sync_nodes(p_graph_name, v_parts[1], v_parts[2]) INTO v_synced;
    ANALYZE pdb_mapped_node_map;

    graph_id := v_graph_id;
    nodes_synced := v_synced;
    RETURN NEXT;
END $$;
