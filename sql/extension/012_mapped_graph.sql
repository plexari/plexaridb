-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Mapped Graph Layer
--
-- Maps arbitrary PostgreSQL tables (across any schema) into
-- pdb_nodes/pdb_edges, enabling Cypher queries over relational data.
--
-- Features:
--   - Multi-schema: tables live in any schema, qualified as schema.table
--   - Composite PKs / FKs via array columns
--   - Views registerable as node sources (read-only, no refresh mutation)
--   - Auto-discovery via pdb_mapped_graph_auto_register()
--   - Tombstoned node_id map: delete+reinsert keeps the original node_id
--
-- A bare table name is accepted: the defaults are schema = 'public' and a
-- single-column id.
--
-- Usage:
--   SELECT pdb_mapped_graph_create('hr', 'hr.employees', ARRAY['id']);
--   SELECT pdb_mapped_graph_add_relation('hr', 'hr.employees', ARRAY['manager_id'],
--                                         'hr.employees', 'MANAGES');
--   SELECT pdb_mapped_graph_auto_register('company', ARRAY['sales','support','hr','finance']);
-- ============================================================================

-- Catalog: registered table → graph mappings
CREATE TABLE IF NOT EXISTS pdb_mapped_graph_mappings (
    mapping_id         SERIAL PRIMARY KEY,
    graph_name         TEXT NOT NULL,
    graph_id           INTEGER NOT NULL,
    mapping_type       TEXT NOT NULL CHECK (mapping_type IN ('node', 'edge')),
    source_schema      TEXT NOT NULL DEFAULT 'public',
    source_table       TEXT NOT NULL,
    id_column          TEXT,                -- legacy single-col (kept populated)
    id_columns         TEXT[],              -- authoritative; composite-key array
    label_expr         TEXT,
    properties_columns TEXT[],
    -- Edge-specific fields
    fk_column          TEXT,                -- legacy single-col
    fk_columns         TEXT[],              -- composite FK
    target_schema      TEXT,
    target_table       TEXT,
    edge_type          TEXT,
    created_at         TIMESTAMP DEFAULT NOW(),
    -- 'topology': the store holds a node's id, label and graph, and its
    -- values stay in the source table.  One graph does not mix.
    storage            TEXT NOT NULL DEFAULT 'copy'
                       CHECK (storage IN ('copy', 'topology')),
    source_oid         OID,                 -- the source of a topology graph
    key_type           OID,                 -- its key's type, when one column keys it
    -- A join table: a row is a relationship, with no node of its own.
    -- id_columns name the from node and fk_columns the to node.
    from_schema        TEXT,
    from_table         TEXT,
    -- A topology graph's source: the view in plexaridb_sources that holds
    -- PostgreSQL to the columns the graph reads (the anchor, below), the type
    -- of each key column at registration, and the column each listed property
    -- reads now (properties_columns keeps the names Cypher sees).
    anchor_oid         OID,
    key_types          OID[],
    properties_sources TEXT[],
    -- False for a registration a restore brought back (pdb_graph_dump) until
    -- pdb_mapped_graph_verify has checked it against the restored tables:
    -- meanwhile nothing syncs the graph or reads or writes its sources.
    verified           BOOLEAN NOT NULL DEFAULT true
);

CREATE INDEX IF NOT EXISTS idx_vgm_graph_name ON pdb_mapped_graph_mappings(graph_name);

-- The anchors' schema.  Only the extension's owner may create in it, so no
-- role can take an anchor's name, or put an object where an anchor goes.
-- Anchors are named from the sequence, so no name is ever used twice.
CREATE SCHEMA IF NOT EXISTS plexaridb_sources;
REVOKE ALL ON SCHEMA plexaridb_sources FROM PUBLIC;
COMMENT ON SCHEMA plexaridb_sources IS
'The anchors of topology graph sources: views that return no row and hold PostgreSQL to the columns a graph reads. Made and dropped by the plexaridb functions only.';
CREATE SEQUENCE IF NOT EXISTS pdb_mapped_anchor_seq;
REVOKE ALL ON SEQUENCE pdb_mapped_anchor_seq FROM PUBLIC;

-- A registered graph's owner: the role that first registered into it.  Every
-- read of its sources on the graph's behalf runs as this role, in a
-- security-restricted operation (mapped_graph_owner.c), so a source's code
-- -- a view's function, a policy -- never runs as a role that did not choose
-- to read it.  No role is granted the table; the claim writes it as its owner.
CREATE TABLE IF NOT EXISTS pdb_mapped_graph_owner (
    graph_id   INTEGER PRIMARY KEY REFERENCES pdb_graphs (graph_id) ON DELETE CASCADE,
    owner_oid  OID  NOT NULL,
    owner_name NAME NOT NULL
);
REVOKE ALL ON pdb_mapped_graph_owner FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_mapped_as_owner(p_graph_name TEXT, p_action TEXT, p_args TEXT[])
RETURNS TEXT
AS 'MODULE_PATHNAME', '_pdb_mapped_as_owner' LANGUAGE C VOLATILE;
CREATE OR REPLACE FUNCTION _pdb_mapped_owner_guard(p_graph_name TEXT)
RETURNS VOID
AS 'MODULE_PATHNAME', '_pdb_mapped_owner_guard' LANGUAGE C VOLATILE;
CREATE OR REPLACE FUNCTION _pdb_mapped_as_caller(p_action TEXT)
RETURNS VOID
AS 'MODULE_PATHNAME', '_pdb_mapped_as_caller' LANGUAGE C VOLATILE STRICT;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_as_caller(TEXT) FROM PUBLIC;
CREATE OR REPLACE FUNCTION _pdb_mapped_claim_owner(p_graph_id INTEGER)
RETURNS VOID
AS 'MODULE_PATHNAME', '_pdb_mapped_claim_owner' LANGUAGE C VOLATILE STRICT;
CREATE OR REPLACE FUNCTION _pdb_mapped_owner_check(p_graph_id INTEGER)
RETURNS VOID
AS 'MODULE_PATHNAME', '_pdb_mapped_owner_check' LANGUAGE C VOLATILE STRICT;
CREATE OR REPLACE FUNCTION _pdb_mapped_owns(p_graph_id INTEGER)
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', '_pdb_mapped_owns' LANGUAGE C VOLATILE STRICT;
CREATE OR REPLACE FUNCTION _pdb_mapped_release_owner(p_graph_id INTEGER)
RETURNS VOID
AS 'MODULE_PATHNAME', '_pdb_mapped_release_owner' LANGUAGE C VOLATILE STRICT;
CREATE OR REPLACE FUNCTION _pdb_mapped_change_log_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', '_pdb_mapped_change_log_guard' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_change_log_guard() FROM PUBLIC;
CREATE OR REPLACE FUNCTION _pdb_mapped_anchor_put(p_graph_id INTEGER, p_source OID,
                                                    p_names TEXT[], p_columns TEXT[], p_old OID)
RETURNS OID
AS 'MODULE_PATHNAME', '_pdb_mapped_anchor_put' LANGUAGE C VOLATILE;
CREATE OR REPLACE FUNCTION _pdb_mapped_anchor_drop(p_graph_id INTEGER, p_anchor OID, p_source OID)
RETURNS VOID
AS 'MODULE_PATHNAME', '_pdb_mapped_anchor_drop' LANGUAGE C VOLATILE;
CREATE OR REPLACE FUNCTION _pdb_mapped_anchor_columns(p_anchor OID)
RETURNS TABLE(name TEXT, attnum INT2)
AS 'MODULE_PATHNAME', '_pdb_mapped_anchor_columns' LANGUAGE C STABLE STRICT;
CREATE OR REPLACE FUNCTION _pdb_mapped_anchor_internal()
RETURNS BOOLEAN
AS 'MODULE_PATHNAME', '_pdb_mapped_anchor_internal' LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_anchor_internal() FROM PUBLIC;
CREATE OR REPLACE FUNCTION _pdb_mapped_require_verified(p_graph_id INTEGER)
RETURNS VOID
AS 'MODULE_PATHNAME', '_pdb_mapped_require_verified' LANGUAGE C VOLATILE;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_require_verified(INTEGER) FROM PUBLIC;
-- Whether every mapping of the graph is verified (see the verified column).
CREATE OR REPLACE FUNCTION _pdb_mapped_verified(p_graph_id INTEGER)
RETURNS BOOLEAN
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                        WHERE m.graph_id = p_graph_id AND NOT m.verified)
$$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_verified(INTEGER) FROM PUBLIC;

-- Upgrade path: a mapping catalog from an older install has no source_schema
-- column; add it and the other multi-schema and composite-key columns.
DO $mig$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_attribute a
               JOIN pg_class c ON c.oid = a.attrelid
               WHERE c.relname = 'pdb_mapped_graph_mappings'
                 AND c.relnamespace = 'plexaridb'::regnamespace)
       AND NOT EXISTS (SELECT 1 FROM pg_attribute
                       WHERE attrelid = 'pdb_mapped_graph_mappings'::regclass
                         AND attname = 'source_schema')
    THEN
        ALTER TABLE pdb_mapped_graph_mappings
            ADD COLUMN source_schema TEXT NOT NULL DEFAULT 'public',
            ADD COLUMN id_columns    TEXT[],
            ADD COLUMN fk_columns    TEXT[],
            ADD COLUMN target_schema TEXT;
        ALTER TABLE pdb_mapped_graph_mappings
            ALTER COLUMN id_column DROP NOT NULL;
    END IF;
END $mig$;

-- Stable ID mapping: source PK → node_id (survives refresh; tombstoned delete)
-- source_pk is TEXT[], one element per key column, so composite keys are
-- native.  Using TEXT[] lets the btree index on (graph_id, source_schema,
-- source_table, source_pk) be used directly for equality joins, including
-- composite FKs; a single TEXT with the columns joined by a separator
-- would have to be rebuilt on the join side and defeat the index.
-- No surrogate key: a row is its (graph, source, key), and nothing names a row
-- otherwise; a serial id and its index would add a large share of each
-- row's size.
CREATE TABLE IF NOT EXISTS pdb_mapped_node_map (
    graph_id      INTEGER NOT NULL,
    source_schema TEXT NOT NULL DEFAULT 'public',
    source_table  TEXT NOT NULL,
    source_pk     TEXT[] NOT NULL,
    node_id       BIGINT NOT NULL,
    deleted_at    TIMESTAMP,
    UNIQUE (graph_id, source_schema, source_table, source_pk)
);

-- Upgrade path for a node map from an older install: add source_schema
-- when it is missing, and convert a TEXT source_pk (the key columns joined
-- with the 0x1F separator) to TEXT[].  A fresh install changes nothing.
DO $mig2$
DECLARE
    v_coltype regtype;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_attribute
                   WHERE attrelid = 'pdb_mapped_node_map'::regclass
                     AND attname = 'source_schema')
    THEN
        ALTER TABLE pdb_mapped_node_map
            ADD COLUMN source_schema TEXT NOT NULL DEFAULT 'public',
            ADD COLUMN deleted_at    TIMESTAMP;
        -- Legacy uniqueness was (graph_id, source_table, source_pk); tighten.
        BEGIN
            ALTER TABLE pdb_mapped_node_map
                DROP CONSTRAINT pdb_mapped_node_map_graph_id_source_table_source_pk_key;
        EXCEPTION WHEN undefined_object THEN END;
        BEGIN
            ALTER TABLE pdb_mapped_node_map
                ADD CONSTRAINT pdb_mapped_node_map_uniq
                UNIQUE (graph_id, source_schema, source_table, source_pk);
        EXCEPTION WHEN duplicate_object THEN END;
    END IF;

    -- Convert source_pk TEXT -> TEXT[] (native composite keys).
    SELECT atttypid::regtype INTO v_coltype
    FROM pg_attribute
    WHERE attrelid = 'pdb_mapped_node_map'::regclass AND attname = 'source_pk';

    IF v_coltype = 'text'::regtype THEN
        ALTER TABLE pdb_mapped_node_map ADD COLUMN source_pk_new TEXT[];
        UPDATE pdb_mapped_node_map
            SET source_pk_new = string_to_array(source_pk, E'\x1F');
        ALTER TABLE pdb_mapped_node_map ALTER COLUMN source_pk_new SET NOT NULL;
        BEGIN
            ALTER TABLE pdb_mapped_node_map DROP CONSTRAINT pdb_mapped_node_map_uniq;
        EXCEPTION WHEN undefined_object THEN END;
        BEGIN
            ALTER TABLE pdb_mapped_node_map
              DROP CONSTRAINT pdb_mapped_node_map_graph_id_source_schema_source_table_so_key;
        EXCEPTION WHEN undefined_object THEN END;
        ALTER TABLE pdb_mapped_node_map DROP COLUMN source_pk;
        ALTER TABLE pdb_mapped_node_map RENAME COLUMN source_pk_new TO source_pk;
        ALTER TABLE pdb_mapped_node_map
            ADD CONSTRAINT pdb_mapped_node_map_uniq
            UNIQUE (graph_id, source_schema, source_table, source_pk);
    END IF;
END $mig2$;

-- The unique constraint's index is the lookup by key: a second index on the
-- same columns would double what each map row costs and serve nothing more.
DROP INDEX IF EXISTS idx_vnm_lookup;

-- A mapping names a node: the reference rule's triggers (002_core_crud.sql)
-- stand in for pdb_mapped_node_map_node_fk, which pdb_nodes, on the access
-- method, cannot carry.  The check fires at the end of the statement, as a
-- foreign key's would: the sync writes its map rows in the main INSERT and
-- their nodes in a CTE that PostgreSQL runs after it.
-- A read of a topology graph's values starts from the node: idx_vnm_node_id
-- below serves it, with or without the graph, since a node is in one graph.

DROP TRIGGER IF EXISTS pdb_mapped_node_map_node_ref ON pdb_mapped_node_map;
CREATE TRIGGER pdb_mapped_node_map_node_ref
    AFTER INSERT OR UPDATE OF node_id ON pdb_mapped_node_map
    FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('node_id', 'pdb_mapped_node_map_node_fk');
DROP TRIGGER IF EXISTS pdb_nodes_ref_mapped_del ON pdb_nodes;
CREATE TRIGGER pdb_nodes_ref_mapped_del
    AFTER DELETE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('pdb_mapped_node_map', 'node_id');
DROP TRIGGER IF EXISTS pdb_nodes_ref_mapped_trunc ON pdb_nodes;
CREATE TRIGGER pdb_nodes_ref_mapped_trunc
    AFTER TRUNCATE ON pdb_nodes
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('pdb_mapped_node_map', 'node_id');
CREATE INDEX IF NOT EXISTS idx_vnm_node_id
    ON pdb_mapped_node_map(node_id);

-- ============================================================================
-- Internal helpers
-- ============================================================================

-- Split "schema.table" into (schema, table). For bare "table", resolve via
-- search_path (using to_regclass) — matches what CREATE TABLE / SELECT would see.
-- Falls back to 'public' if unresolved.
CREATE OR REPLACE FUNCTION _pdb_split_qualified(p_name TEXT,
                                                OUT schema_name TEXT,
                                                OUT table_name  TEXT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts TEXT[];
    v_oid   OID;
BEGIN
    v_parts := string_to_array(p_name, '.');
    IF array_length(v_parts, 1) = 2 THEN
        schema_name := v_parts[1];
        table_name  := v_parts[2];
        RETURN;
    ELSIF array_length(v_parts, 1) = 1 THEN
        table_name := v_parts[1];
        -- Resolve via search_path using to_regclass; yields the effective schema
        v_oid := to_regclass(quote_ident(table_name));
        IF v_oid IS NOT NULL THEN
            SELECT n.nspname INTO schema_name
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.oid = v_oid;
        ELSE
            schema_name := 'public';
        END IF;
    ELSE
        RAISE EXCEPTION 'Invalid qualified name "%"', p_name;
    END IF;
END $$;

-- Emit an ARRAY[col1::text, col2::text, ...]::text[] expression over the
-- source alias "src". Always returns an array — single- and multi-column
-- forms are identical (simpler, and matches the TEXT[] source_pk column).
-- The explicit ::text[] cast gives the planner a typed value so the btree
-- index on source_pk can be used for equality joins.
CREATE OR REPLACE FUNCTION _pdb_composite_pk_expr(p_columns TEXT[])
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts TEXT[];
    v_col   TEXT;
BEGIN
    v_parts := ARRAY[]::TEXT[];
    FOREACH v_col IN ARRAY p_columns LOOP
        v_parts := v_parts || format('src.%I::text', v_col);
    END LOOP;
    RETURN 'ARRAY[' || array_to_string(v_parts, ', ') || ']::text[]';
END $$;

-- Validate a table OR view exists; return true if it does
CREATE OR REPLACE FUNCTION _pdb_source_exists(p_schema TEXT, p_table TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXISTS (
        SELECT 1 FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = p_schema
          AND c.relname = p_table
          AND c.relkind IN ('r', 'v', 'm', 'p')   -- table, view, matview, partitioned
    )
$$;

-- Validate a column exists on a relation (table or view)
CREATE OR REPLACE FUNCTION _pdb_column_exists(p_schema TEXT, p_table TEXT, p_column TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXISTS (
        SELECT 1 FROM pg_attribute a
        JOIN pg_class c ON c.oid = a.attrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = p_schema
          AND c.relname = p_table
          AND a.attname = p_column
          AND a.attnum > 0
          AND NOT a.attisdropped
    )
$$;

-- ============================================================================
-- pdb_mapped_graph_create(graph, source, id_columns, [label], [properties])
--
-- The primary registration call. Source can be 'table' (implying public schema) or
-- 'schema.table'. id_columns is an array of columns forming the logical PK
-- (single- or multi-column).
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_graph_create(
    p_graph_name         TEXT,
    p_source             TEXT,
    p_id_columns         TEXT[],
    p_label_expr         TEXT DEFAULT NULL,
    p_properties_columns TEXT[] DEFAULT NULL
)
RETURNS TABLE(graph_id INTEGER, nodes_synced BIGINT)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_schema   TEXT;
    v_table    TEXT;
    v_graph_id INTEGER;
    v_label    TEXT;
    v_synced   BIGINT;
    v_col      TEXT;
    v_oid      OID;
BEGIN
    SELECT s.schema_name, s.table_name INTO v_schema, v_table
    FROM _pdb_split_qualified(p_source) s;

    IF NOT _pdb_source_exists(v_schema, v_table) THEN
        RAISE EXCEPTION 'Source "%.%" does not exist (table or view)', v_schema, v_table;
    END IF;
    v_oid := _pdb_mapped_register_oid(p_graph_name, v_schema, v_table);

    IF p_id_columns IS NULL OR array_length(p_id_columns, 1) = 0 THEN
        RAISE EXCEPTION 'id_columns must contain at least one column';
    END IF;

    FOREACH v_col IN ARRAY p_id_columns LOOP
        IF NOT _pdb_column_exists(v_schema, v_table, v_col) THEN
            RAISE EXCEPTION 'Column "%" does not exist on %.%', v_col, v_schema, v_table;
        END IF;
    END LOOP;
    PERFORM _pdb_mapped_key_types_stable(v_oid, p_id_columns);
    PERFORM _pdb_mapped_identity_covers(v_oid, p_id_columns);

    IF p_properties_columns IS NOT NULL THEN
        FOREACH v_col IN ARRAY p_properties_columns LOOP
            IF NOT _pdb_column_exists(v_schema, v_table, v_col) THEN
                RAISE EXCEPTION 'Properties column "%" does not exist on %.%',
                    v_col, v_schema, v_table;
            END IF;
        END LOOP;
    END IF;

    -- Create or find graph
    SELECT g.graph_id INTO v_graph_id
    FROM pdb_graphs g WHERE g.graph_name = p_graph_name;
    -- The default graph syncs only as a topology graph; the mapping guard
    -- (_pdb_mapped_storage_guard) holds it for every writer, and this says
    -- so before any work is done.
    IF v_graph_id = 1 THEN
        RAISE EXCEPTION 'the default graph cannot hold a copying registration of %.%',
            v_schema, v_table
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Create a named graph for it (pdb_mapped_graph_create(''my_graph'', ...)), or register it with pdb_mapped_graph_create_topology.';
    END IF;
    IF v_graph_id IS NULL THEN
        v_graph_id := pdb_create_graph(p_graph_name);
    END IF;
    PERFORM _pdb_mapped_claim_owner(v_graph_id);

    v_label := COALESCE(p_label_expr, upper(left(v_table, 1)) || substr(v_table, 2));

    -- Duplicate check
    IF EXISTS (
        SELECT 1 FROM pdb_mapped_graph_mappings
        WHERE graph_name = p_graph_name
          AND source_schema = v_schema
          AND source_table = v_table
          AND mapping_type = 'node'
    ) THEN
        RAISE EXCEPTION 'Source %.% is already registered in mapped graph "%"',
            v_schema, v_table, p_graph_name;
    END IF;

    INSERT INTO pdb_mapped_graph_mappings
        (graph_name, graph_id, mapping_type, source_schema, source_table,
         id_column, id_columns, label_expr, properties_columns, source_oid)
    VALUES
        (p_graph_name, v_graph_id, 'node', v_schema, v_table,
         p_id_columns[1], p_id_columns, v_label, p_properties_columns, v_oid);

    SELECT pdb_mapped_graph_sync_nodes(p_graph_name, v_schema, v_table)
        INTO v_synced;

    -- ANALYZE pdb_mapped_node_map after bulk insert so the planner uses
    -- hash joins (not nested loops) when add_relation runs against it.
    -- Without this, add_relation over a large freshly-registered table runs
    -- quadratic nested loops against stale, near-empty statistics.
    ANALYZE pdb_mapped_node_map;

    graph_id := v_graph_id;
    nodes_synced := v_synced;
    RETURN NEXT;
END $$;

-- Backward-compatible overload: accepts bare source name + single id_column text.
CREATE OR REPLACE FUNCTION pdb_mapped_graph_create(
    p_graph_name         TEXT,
    p_source_table       TEXT,
    p_id_column          TEXT,
    p_label_expr         TEXT DEFAULT NULL,
    p_properties_columns TEXT[] DEFAULT NULL
)
RETURNS TABLE(graph_id INTEGER, nodes_synced BIGINT)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT * FROM pdb_mapped_graph_create(
        p_graph_name, p_source_table, ARRAY[p_id_column],
        p_label_expr, p_properties_columns);
END $$;

-- ============================================================================
-- pdb_mapped_graph_sync_nodes(graph, schema, table) -- as the graph's owner
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_graph_sync_nodes(
    p_graph_name    TEXT,
    p_source_schema TEXT,
    p_source_table  TEXT
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_tenant_refuse_tool('mapped graph sync');
    RETURN _pdb_mapped_as_owner(p_graph_name, 'sync_nodes',
                                  ARRAY[p_source_schema, p_source_table])::bigint;
END $$;

CREATE OR REPLACE FUNCTION _pdb_mapped_sync_nodes_body(
    p_graph_name    TEXT,
    p_source_schema TEXT,
    p_source_table  TEXT
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_mapping    RECORD;
    v_props_expr TEXT;
    v_pk_expr    TEXT;
    v_id_cols    TEXT[];
    v_sql        TEXT;
    v_synced     BIGINT := 0;
    v_src        TEXT;
BEGIN
    -- An owner's tool: it writes graph rows from another table's, not the
    -- tenant's own writes (tenant_guard.c).
    PERFORM pdb_tenant_refuse_tool('mapped graph sync');
    -- Exempt the sync's own writes from the mapped write guard
    -- (027_mapped_write_guard.sql).  The guard refuses user writes to
    -- synced rows; this function IS the sync, so its writes are the
    -- legitimate ones.  SET LOCAL is load-bearing: it is scoped to the
    -- transaction, so if this function raises mid-run the flag dies with
    -- the aborted transaction rather than surviving into the caller's
    -- next statement and silently disabling the guard.
    SET LOCAL plexaridb.mapped_sync_in_progress = 'on';

    SELECT * INTO v_mapping
    FROM pdb_mapped_graph_mappings
    WHERE graph_name = p_graph_name
      AND source_schema = p_source_schema
      AND source_table  = p_source_table
      AND mapping_type  = 'node';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No node mapping for %.% in graph "%"',
            p_source_schema, p_source_table, p_graph_name;
    END IF;
    v_src := _pdb_mapped_source_rel(v_mapping.graph_id, p_source_schema, p_source_table);

    v_id_cols := COALESCE(v_mapping.id_columns, ARRAY[v_mapping.id_column]);
    v_pk_expr := _pdb_composite_pk_expr(v_id_cols);

    -- Properties expression (uses alias "s" which will be src alias in the CTE below)
    IF v_mapping.storage = 'topology' THEN
        v_props_expr := '''{}''::jsonb';  -- the values stay in the source
    ELSIF v_mapping.properties_columns IS NOT NULL THEN
        SELECT string_agg(format('%L, s.%I', col, col), ', ') INTO v_props_expr
        FROM unnest(v_mapping.properties_columns) AS col;
        v_props_expr := 'jsonb_build_object(' || COALESCE(v_props_expr, '') || ')';
    ELSE
        v_props_expr := format('to_jsonb(s.*) %s',
            (SELECT string_agg(format('- %L', col), ' ') FROM unnest(v_id_cols) AS col));
    END IF;
    IF v_mapping.storage IS DISTINCT FROM 'topology' THEN
        -- pgvector columns as lists, not their text
        v_props_expr := '(' || v_props_expr || ')' || _pdb_mapped_vector_props(
            v_mapping.source_oid, 's',
            CASE WHEN v_mapping.properties_columns IS NOT NULL THEN v_mapping.properties_columns END,
            CASE WHEN v_mapping.properties_columns IS NULL THEN v_id_cols END);
    END IF;

    -- Fast-path detection: is this the first register for this
    -- (graph, schema, table)?  If yes, the ON CONFLICT machinery
    -- can be skipped entirely.  If any mapping row already exists,
    -- fall through to the upsert path for correctness (node_id
    -- stability across refresh).
    DECLARE
        v_existing_rows BIGINT;
        v_is_first_register BOOLEAN;
    BEGIN
        SELECT count(*) INTO v_existing_rows
        FROM pdb_mapped_node_map m
        WHERE m.graph_id = v_mapping.graph_id
          AND m.source_schema = p_source_schema
          AND m.source_table = p_source_table;
        v_is_first_register := (v_existing_rows = 0);

        IF v_is_first_register THEN
            -- FAST PATH: plain INSERT, no ON CONFLICT. Safe because the
            -- check above found no existing mappings.
            v_sql := format(
                'WITH src_prep AS ( '
                '    SELECT %s AS pk, %s AS props FROM %s s '
                '), '
                'allocated AS ( '
                '    SELECT pk, props, pdb_next_node_id() AS nid FROM src_prep '
                '), '
                'map_insert AS ( '
                '    INSERT INTO pdb_mapped_node_map '
                '        (graph_id, source_schema, source_table, source_pk, node_id) '
                '    SELECT %s, %L, %L, pk, nid FROM allocated '
                ') '
                'INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) '
                'SELECT a.nid, %L, a.props, %s, ARRAY[%L] FROM allocated a',
                replace(v_pk_expr, 'src.', 's.'),
                v_props_expr,
                v_src,
                v_mapping.graph_id, p_source_schema, p_source_table,
                v_mapping.label_expr,
                v_mapping.graph_id,
                v_mapping.label_expr
            );
        ELSE
            -- UPSERT PATH: some rows may already exist; their node_ids must be
            -- preserved (stability guarantee).  The ids that exist are
            -- updated, the rest inserted (no ON CONFLICT: it needs a b-tree
            -- key, which the node table on the graph access method does not
            -- have).  The insert's NOT EXISTS reads the statement's
            -- snapshot, so the rows node_update changes are not inserted
            -- again.
            v_sql := format(
                'WITH src_prep AS ( '
                '    SELECT %s AS pk, %s AS props FROM %s s '
                '), '
                'allocated AS ( '
                '    SELECT sp.pk, sp.props, '
                '           COALESCE(m.node_id, pdb_next_node_id()) AS nid '
                '    FROM src_prep sp '
                '    LEFT JOIN pdb_mapped_node_map m '
                '        ON m.graph_id = %s '
                '       AND m.source_schema = %L '
                '       AND m.source_table  = %L '
                '       AND m.source_pk     = sp.pk '
                '), '
                'node_update AS ( '
                '    UPDATE pdb_nodes n SET '
                '        node_type   = %L, '
                '        properties  = a.props, '
                '        node_labels = ARRAY[%L], '
                '        updated_at  = NOW() '
                '    FROM allocated a WHERE n.node_id = a.nid '
                '), '
                'node_insert AS ( '
                '    INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels) '
                '    SELECT a.nid, %L, a.props, %s, ARRAY[%L] FROM allocated a '
                '    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = a.nid) '
                ') '
                'INSERT INTO pdb_mapped_node_map '
                '    (graph_id, source_schema, source_table, source_pk, node_id, deleted_at) '
                'SELECT %s, %L, %L, a.pk, a.nid, NULL FROM allocated a '
                'ON CONFLICT (graph_id, source_schema, source_table, source_pk) '
                'DO UPDATE SET deleted_at = NULL',
                replace(v_pk_expr, 'src.', 's.'),
                v_props_expr,
                v_src,
                v_mapping.graph_id, p_source_schema, p_source_table,
                v_mapping.label_expr,
                v_mapping.label_expr,
                v_mapping.label_expr,
                v_mapping.graph_id,
                v_mapping.label_expr,
                v_mapping.graph_id, p_source_schema, p_source_table
            );
        END IF;
        EXECUTE v_sql;
        GET DIAGNOSTICS v_synced = ROW_COUNT;
    END;

    -- Step 2: Tombstone map entries whose source row has disappeared
    v_sql := format(
        'UPDATE pdb_mapped_node_map m '
        '   SET deleted_at = NOW() '
        ' WHERE m.graph_id = %s '
        '   AND m.source_schema = %L '
        '   AND m.source_table  = %L '
        '   AND m.deleted_at IS NULL '
        '   AND NOT EXISTS ( '
        '     SELECT 1 FROM %s src WHERE %s = m.source_pk '
        '   )',
        v_mapping.graph_id, p_source_schema, p_source_table,
        v_src, v_pk_expr
    );
    EXECUTE v_sql;
    PERFORM _pdb_mapped_source_held(v_mapping.graph_id, p_source_schema, p_source_table, v_src);

    -- Also delete nodes for tombstoned map entries (rows removed from
    -- source).  Incident edges first: a node an edge names refuses
    -- deletion, so edge rows go before their endpoints.
    --
    -- STATED LIMIT: this deletes incident edges of EVERY type, including
    -- user-created ones the guard otherwise protects.  It is NOT scoped to
    -- reserved types, and deliberately so -- the endpoint rule
    -- (001_schema.sql, 002_core_crud.sql) keeps ON DELETE RESTRICT's
    -- meaning, so an edge cannot outlive its endpoint.  When a source row
    -- is deleted its node must go, and anything attached to it goes with
    -- it.  Scoping this to reserved types would not preserve the user
    -- edge; it would fail the node delete instead.
    -- pdb-edge-delete-ok: endpoint-forced node cascade. A node an edge
    -- names refuses deletion, so an edge cannot outlive its endpoint;
    -- scoping this to reserved types would fail the node delete instead.
    DELETE FROM pdb_edges_topology e
     WHERE e.from_node IN (
           SELECT m.node_id FROM pdb_mapped_node_map m
           WHERE m.graph_id = v_mapping.graph_id
             AND m.source_schema = p_source_schema
             AND m.source_table = p_source_table
             AND m.deleted_at IS NOT NULL)
        OR e.to_node IN (
           SELECT m.node_id FROM pdb_mapped_node_map m
           WHERE m.graph_id = v_mapping.graph_id
             AND m.source_schema = p_source_schema
             AND m.source_table = p_source_table
             AND m.deleted_at IS NOT NULL);
    DELETE FROM pdb_nodes
     WHERE graph_id = v_mapping.graph_id
       AND node_id IN (
           SELECT m.node_id FROM pdb_mapped_node_map m
           WHERE m.graph_id = v_mapping.graph_id
             AND m.source_schema = p_source_schema
             AND m.source_table  = p_source_table
             AND m.deleted_at IS NOT NULL
       );

    -- Step 5: Ensure junction membership so algorithms see these nodes
    -- (named graphs only: default-graph membership is the row's bit).
    INSERT INTO pdb_node_graphs (node_id, graph_id)
    SELECT m.node_id, v_mapping.graph_id
    FROM pdb_mapped_node_map m
    WHERE m.graph_id = v_mapping.graph_id
      AND v_mapping.graph_id <> 1
      AND m.source_schema = p_source_schema
      AND m.source_table  = p_source_table
      AND m.deleted_at IS NULL
    ON CONFLICT (node_id, graph_id) DO NOTHING;

    RETURN v_synced;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_sync_nodes_body(TEXT, TEXT, TEXT) FROM PUBLIC;

-- Backward-compatible wrapper for the call form sync_nodes(graph, table),
-- which names no schema.
CREATE OR REPLACE FUNCTION pdb_mapped_graph_sync_nodes(
    p_graph_name   TEXT,
    p_source_table TEXT
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_schema TEXT;
    v_table  TEXT;
BEGIN
    SELECT s.schema_name, s.table_name INTO v_schema, v_table
    FROM _pdb_split_qualified(p_source_table) s;
    RETURN pdb_mapped_graph_sync_nodes(p_graph_name, v_schema, v_table);
END $$;

-- ============================================================================
-- pdb_mapped_graph_add_relation — composite-FK version
-- ============================================================================
-- RESERVING A TYPE MUST NOT DESTROY EXISTING EDGES.
--
-- The sync owns edges by type: an edge type is the sync's only once a
-- mapping row reserves it; before that, a user edge of that type is
-- legitimate and the write guard correctly ALLOWS it.  Registering the
-- type here would make sync_edges' DELETE-then-INSERT rebuild delete
-- those rows -- and silently, since a rebuild reports only what it
-- synced.
--
-- The coarse per-type rule is safe because a collision "fails in the
-- safe direction -- a loud refusal, not silent loss".  That is only
-- true if the reserved set is fixed when the user writes.  It is not:
-- it GROWS, and growth is retroactive.  So the reservation is what has
-- to fail loudly.
--
-- Refusing rather than warning is deliberate: a warning in a batch
-- registration script is functionally silent.
CREATE OR REPLACE FUNCTION _pdb_mapped_reserve_edge_type(
    p_graph_name TEXT,
    p_graph_id   INTEGER,
    p_edge_type  TEXT
)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_preexisting BIGINT;   -- edges a reservation would destroy
BEGIN
    -- A sync rebuilds a type from its one source: it deletes the type's edges
    -- and writes its own, so a second source of the type would lose its edges
    -- at the first one's next sync.
    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                WHERE m.graph_id = p_graph_id AND m.edge_type = p_edge_type) THEN
        RAISE EXCEPTION 'edge type "%" already belongs to another relation of graph "%"',
            p_edge_type, p_graph_name
            USING ERRCODE = 'duplicate_object',
                  DETAIL  = 'A sync rebuilds an edge type from one source, so a second source would lose its edges.',
                  HINT    = 'Register this relation under a different edge type name.';
    END IF;

    SELECT count(*) INTO v_preexisting
      FROM pdb_edges_topology
     WHERE graph_id = p_graph_id
       AND edge_type_id = (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = p_edge_type);

    IF v_preexisting > 0 THEN
        RAISE EXCEPTION
            'cannot reserve edge type "%" for graph "%": % existing edge(s) '
            'of that type would be destroyed',
            p_edge_type, p_graph_name, v_preexisting
            USING ERRCODE = 'feature_not_supported',
                  DETAIL  = 'Registering a relation makes its edge type '
                            'sync-owned, and every refresh rebuilds that '
                            'type from the source foreign key.  Edges of '
                            'this type that already exist were created '
                            'outside the sync and would be deleted without '
                            'warning by the first rebuild.',
                  HINT    = 'Re-type or remove the existing edges first, or '
                            'register this relation under a different edge '
                            'type name.';
    END IF;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_reserve_edge_type(TEXT, INTEGER, TEXT) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_mapped_graph_add_relation(
    p_graph_name     TEXT,
    p_source         TEXT,   -- schema.table or table
    p_fk_columns     TEXT[],
    p_target         TEXT,   -- schema.table or table
    p_edge_type      TEXT
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src_schema     TEXT;
    v_src_table      TEXT;
    v_tgt_schema     TEXT;
    v_tgt_table      TEXT;
    v_graph_id       INTEGER;
    v_col            TEXT;
    v_synced         BIGINT;
    v_oid            OID;
BEGIN
    SELECT s.schema_name, s.table_name INTO v_src_schema, v_src_table
    FROM _pdb_split_qualified(p_source) s;
    SELECT s.schema_name, s.table_name INTO v_tgt_schema, v_tgt_table
    FROM _pdb_split_qualified(p_target) s;

    SELECT g.graph_id INTO v_graph_id
    FROM pdb_graphs g WHERE g.graph_name = p_graph_name;
    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Mapped graph "%" does not exist', p_graph_name;
    END IF;
    PERFORM _pdb_mapped_claim_owner(v_graph_id);

    IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings
                   WHERE graph_name = p_graph_name
                     AND source_schema = v_src_schema
                     AND source_table  = v_src_table
                     AND mapping_type  = 'node') THEN
        RAISE EXCEPTION 'Source %.% is not registered in graph "%"',
            v_src_schema, v_src_table, p_graph_name;
    END IF;
    v_oid := _pdb_mapped_register_oid(p_graph_name, v_src_schema, v_src_table);

    IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings
                   WHERE graph_name = p_graph_name
                     AND source_schema = v_tgt_schema
                     AND source_table  = v_tgt_table
                     AND mapping_type  = 'node') THEN
        RAISE EXCEPTION 'Target %.% is not registered in graph "%"',
            v_tgt_schema, v_tgt_table, p_graph_name;
    END IF;

    IF p_fk_columns IS NULL OR array_length(p_fk_columns, 1) = 0 THEN
        RAISE EXCEPTION 'fk_columns must contain at least one column';
    END IF;
    FOREACH v_col IN ARRAY p_fk_columns LOOP
        IF NOT _pdb_column_exists(v_src_schema, v_src_table, v_col) THEN
            RAISE EXCEPTION 'FK column "%" does not exist on %.%',
                v_col, v_src_schema, v_src_table;
        END IF;
    END LOOP;

    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings
               WHERE graph_name = p_graph_name
                 AND source_schema = v_src_schema
                 AND source_table  = v_src_table
                 AND fk_columns    = p_fk_columns
                 AND target_schema = v_tgt_schema
                 AND target_table  = v_tgt_table
                 AND mapping_type  = 'edge') THEN
        RAISE EXCEPTION 'Relation %.%(%s) -> %.% already registered',
            v_src_schema, v_src_table, array_to_string(p_fk_columns, ','),
            v_tgt_schema, v_tgt_table;
    END IF;

    PERFORM _pdb_mapped_reserve_edge_type(p_graph_name, v_graph_id, p_edge_type);

    INSERT INTO pdb_mapped_graph_mappings
        (graph_name, graph_id, mapping_type, source_schema, source_table,
         id_column, id_columns,
         fk_column, fk_columns, target_schema, target_table, edge_type, source_oid)
    VALUES
        (p_graph_name, v_graph_id, 'edge', v_src_schema, v_src_table,
         NULL, NULL,
         p_fk_columns[1], p_fk_columns, v_tgt_schema, v_tgt_table, p_edge_type, v_oid);
    -- A topology graph holds the foreign-key columns in the source's anchor.
    IF _pdb_mapped_is_topology(v_graph_id) THEN
        PERFORM _pdb_mapped_anchor_set(v_graph_id, v_src_schema, v_src_table);
    END IF;

    SELECT pdb_mapped_graph_sync_edges(
        p_graph_name, v_src_schema, v_src_table,
        p_fk_columns, v_tgt_schema, v_tgt_table, p_edge_type
    ) INTO v_synced;

    RETURN v_synced;
END $$;

-- Backward-compat overload (single-col FK, bare table names)
CREATE OR REPLACE FUNCTION pdb_mapped_graph_add_relation(
    p_graph_name    TEXT,
    p_source_table  TEXT,
    p_fk_column     TEXT,
    p_target_table  TEXT,
    p_edge_type     TEXT
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN pdb_mapped_graph_add_relation(
        p_graph_name, p_source_table, ARRAY[p_fk_column],
        p_target_table, p_edge_type);
END $$;

-- ============================================================================
-- pdb_mapped_graph_sync_edges — composite-FK version
-- ============================================================================
-- Each edge a sync writes probes its endpoints, and a probe into the delta
-- costs more than one into a base.  When the delta is a large part of the
-- store, as it is once a registration's nodes have committed, a build first
-- costs less than the probes it saves.  A transaction's own nodes are staged,
-- not in the delta, so a registration in one transaction builds nothing here.
CREATE OR REPLACE FUNCTION _pdb_mapped_build_if_behind()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Runs inside a sync, which the owner switch refuses for a graph not
    -- yet verified; asked again here, for the graph the switch runs for.
    PERFORM _pdb_mapped_require_verified(NULL);
    IF EXISTS (SELECT 1 FROM pdb_graph_store_health() h
                WHERE h.delta_pending > 1000
                  AND h.delta_pending::bigint * 10 > h.node_count + h.edge_count) THEN
        PERFORM _pdb_mapped_as_caller('build');
    END IF;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_build_if_behind() FROM PUBLIC;

-- As the graph's owner.
CREATE OR REPLACE FUNCTION pdb_mapped_graph_sync_edges(
    p_graph_name    TEXT,
    p_src_schema    TEXT,
    p_src_table     TEXT,
    p_fk_columns    TEXT[],
    p_tgt_schema    TEXT,
    p_tgt_table     TEXT,
    p_edge_type     TEXT
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_tenant_refuse_tool('mapped graph sync');
    RETURN _pdb_mapped_as_owner(p_graph_name, 'sync_edges',
               ARRAY[p_src_schema, p_src_table, p_fk_columns::text,
                     p_tgt_schema, p_tgt_table, p_edge_type])::bigint;
END $$;

CREATE OR REPLACE FUNCTION _pdb_mapped_sync_edges_body(
    p_graph_name    TEXT,
    p_src_schema    TEXT,
    p_src_table     TEXT,
    p_fk_columns    TEXT[],
    p_tgt_schema    TEXT,
    p_tgt_table     TEXT,
    p_edge_type     TEXT
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id       INTEGER;
    v_src_mapping    RECORD;
    v_tgt_mapping    RECORD;
    v_src_pk_expr    TEXT;
    v_fk_expr        TEXT;
    v_fk_not_null    TEXT;
    v_sql            TEXT;
    v_synced         BIGINT := 0;
    v_col            TEXT;
    v_null_parts     TEXT[] := ARRAY[]::TEXT[];
    v_src            TEXT;
BEGIN
    -- An owner's tool: it writes graph rows from another table's, not the
    -- tenant's own writes (tenant_guard.c).
    PERFORM pdb_tenant_refuse_tool('mapped graph sync');
    -- Exempt the sync's own writes -- see the note in
    -- pdb_mapped_graph_sync_nodes above.  The guard refuses writes to
    -- edges of a RESERVED type (the sync owns edges by type, not per edge),
    -- and FK-derived edges are exactly the reserved types, so without this
    -- the sync could not write a single one.
    SET LOCAL plexaridb.mapped_sync_in_progress = 'on';

    SELECT graph_id INTO v_graph_id
    FROM pdb_mapped_graph_mappings
    WHERE graph_name = p_graph_name AND mapping_type = 'node' LIMIT 1;

    SELECT * INTO v_src_mapping
    FROM pdb_mapped_graph_mappings
    WHERE graph_name = p_graph_name
      AND source_schema = p_src_schema
      AND source_table  = p_src_table
      AND mapping_type  = 'node';

    SELECT * INTO v_tgt_mapping
    FROM pdb_mapped_graph_mappings
    WHERE graph_name = p_graph_name
      AND source_schema = p_tgt_schema
      AND source_table  = p_tgt_table
      AND mapping_type  = 'node';
    v_src := _pdb_mapped_source_rel(v_graph_id, p_src_schema, p_src_table);

    -- Build source-side PK expression (for matching src row → pdb_mapped_node_map)
    v_src_pk_expr := _pdb_composite_pk_expr(
        COALESCE(v_src_mapping.id_columns, ARRAY[v_src_mapping.id_column]));

    -- Build FK expression (composite concat over src.*)
    v_fk_expr := _pdb_composite_pk_expr(p_fk_columns);

    -- NULL-any check on FK columns — skip rows where any component is NULL
    FOREACH v_col IN ARRAY p_fk_columns LOOP
        v_null_parts := v_null_parts || format('src.%I IS NOT NULL', v_col);
    END LOOP;
    v_fk_not_null := array_to_string(v_null_parts, ' AND ');

    PERFORM _pdb_mapped_build_if_behind();

    -- Delete existing edges of this type in this graph (full rebuild).
    --
    -- THIS SCOPE IS LOAD-BEARING, and it is what lets a reserved-TYPE rule
    -- stand in for a per-edge provenance map.  (graph_id, edge_type) is
    -- exactly the pair _pdb_mapped_edge_write_guard() tests, so the
    -- deletion scope and the guard predicate are ONE test and cannot drift
    -- apart.  An edge whose type the sync does not own is
    -- untouched here and survives refresh -- which is what makes it
    -- writable in the first place.
    --
    -- Widening this (dropping the edge_type term, or scoping by graph
    -- alone) silently destroys user-created edges that the guard has just
    -- promised are safe -- the silent loss of an accepted write that the
    -- mapped write guard exists to prevent.  The scope and the guard's
    -- per-type predicate change together or not at all.
    DELETE FROM pdb_edges_topology
    WHERE graph_id = v_graph_id
      AND edge_type_id = (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = p_edge_type);

    -- Bulk edge-insert flag: tells the edge insert triggers
    -- (002_core_crud.sql) to skip per-row pdb_edge_scope maintenance,
    -- because pdb_edge_scope is populated directly in a bulk INSERT below.
    PERFORM set_config('plexaridb.bulk_edge_insert', 'on', true);

    -- Insert edges by joining src → source-side map (on src PK), → target-side map (on FK)
    v_sql := format(
        'INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id) '
        'SELECT pdb_next_edge_id(), sm.node_id, tm.node_id, %s, %s '
        'FROM %s src '
        'JOIN pdb_mapped_node_map sm '
        '  ON sm.graph_id = %s '
        ' AND sm.source_schema = %L '
        ' AND sm.source_table  = %L '
        ' AND sm.source_pk     = %s '
        ' AND sm.deleted_at IS NULL '
        'JOIN pdb_mapped_node_map tm '
        '  ON tm.graph_id = %s '
        ' AND tm.source_schema = %L '
        ' AND tm.source_table  = %L '
        ' AND tm.source_pk     = %s '
        ' AND tm.deleted_at IS NULL '
        'WHERE %s',
        pdb_edge_type_id(p_edge_type), v_graph_id,
        v_src,
        v_graph_id, p_src_schema, p_src_table, v_src_pk_expr,
        v_graph_id, p_tgt_schema, p_tgt_table, v_fk_expr,
        v_fk_not_null
    );
    EXECUTE v_sql;
    GET DIAGNOSTICS v_synced = ROW_COUNT;
    PERFORM _pdb_mapped_source_held(v_graph_id, p_src_schema, p_src_table, v_src);

    -- Populate pdb_edge_scope for the newly-inserted edges (bulk, no
    -- trigger; named graphs only -- the default graph's bit is set by
    -- the insert hook).
    INSERT INTO pdb_edge_scope (edge_id, graph_id)
    SELECT edge_id, v_graph_id
    FROM pdb_edges_topology
    WHERE graph_id = v_graph_id AND v_graph_id <> 1
      AND edge_type_id = (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = p_edge_type)
    ON CONFLICT (edge_id, graph_id) DO NOTHING;

    -- Reset the bulk-insert flag.  is_local=true means it resets at the end
    -- of the transaction anyway, but the rest of this transaction's edge
    -- inserts must keep their per-row maintenance.
    PERFORM set_config('plexaridb.bulk_edge_insert', 'off', true);

    -- No build here: a build in this transaction would not see the rows just
    -- staged, so the caller runs one once it has committed.

    -- ANALYZE pdb_edges after bulk insert so the planner has accurate stats
    -- for subsequent add_relation calls (which join against pdb_edges).
    PERFORM _pdb_mapped_as_caller('analyze_edges');

    RETURN v_synced;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_sync_edges_body(TEXT, TEXT, TEXT, TEXT[], TEXT, TEXT, TEXT) FROM PUBLIC;

-- Backward-compat wrapper (single-col FK, bare table names)
CREATE OR REPLACE FUNCTION pdb_mapped_graph_sync_edges(
    p_graph_name   TEXT,
    p_source_table TEXT,
    p_fk_column    TEXT,
    p_target_table TEXT,
    p_edge_type    TEXT
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src_schema TEXT; v_src_table TEXT;
    v_tgt_schema TEXT; v_tgt_table TEXT;
BEGIN
    SELECT s.schema_name, s.table_name INTO v_src_schema, v_src_table
    FROM _pdb_split_qualified(p_source_table) s;
    SELECT s.schema_name, s.table_name INTO v_tgt_schema, v_tgt_table
    FROM _pdb_split_qualified(p_target_table) s;
    RETURN pdb_mapped_graph_sync_edges(
        p_graph_name, v_src_schema, v_src_table,
        ARRAY[p_fk_column], v_tgt_schema, v_tgt_table, p_edge_type);
END $$;

-- ============================================================================
-- pdb_mapped_graph_refresh — re-sync all registered sources, as the graph's
-- owner
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_graph_refresh(p_graph_name TEXT)
RETURNS TABLE(source_table TEXT, nodes_synced BIGINT, edges_synced BIGINT)
LANGUAGE sql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT r.source_table, r.nodes_synced, r.edges_synced
      FROM pg_catalog.jsonb_to_recordset(
               _pdb_mapped_as_owner(p_graph_name, 'refresh', NULL)::jsonb)
           AS r(source_table TEXT, nodes_synced BIGINT, edges_synced BIGINT)
$$;

-- Runs only inside the owner switch, for its own graph (_pdb_mapped_owner_guard).
CREATE OR REPLACE FUNCTION _pdb_mapped_graph_refresh_body(p_graph_name TEXT)
RETURNS TABLE(source_table TEXT, nodes_synced BIGINT, edges_synced BIGINT)
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_mapping RECORD;
    v_nodes   BIGINT;
    v_edges   BIGINT;
BEGIN
    PERFORM _pdb_mapped_owner_guard(p_graph_name);
    IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings WHERE graph_name = p_graph_name) THEN
        RAISE EXCEPTION 'Mapped graph "%" does not exist', p_graph_name;
    END IF;

    -- Sync nodes
    FOR v_mapping IN
        SELECT * FROM pdb_mapped_graph_mappings
        WHERE graph_name = p_graph_name AND mapping_type = 'node'
        ORDER BY mapping_id
    LOOP
        SELECT _pdb_mapped_sync_nodes_body(
            p_graph_name, v_mapping.source_schema, v_mapping.source_table
        ) INTO v_nodes;
        source_table := v_mapping.source_schema || '.' || v_mapping.source_table;
        nodes_synced := v_nodes;
        edges_synced := 0;
        RETURN NEXT;
    END LOOP;

    -- Sync edges
    FOR v_mapping IN
        SELECT * FROM pdb_mapped_graph_mappings
        WHERE graph_name = p_graph_name AND mapping_type = 'edge'
        ORDER BY mapping_id
    LOOP
        IF v_mapping.from_table IS NOT NULL THEN
            v_edges := _pdb_mapped_sync_join(v_mapping.mapping_id);
        ELSE
            SELECT _pdb_mapped_sync_edges_body(
                p_graph_name,
                v_mapping.source_schema, v_mapping.source_table,
                COALESCE(v_mapping.fk_columns, ARRAY[v_mapping.fk_column]),
                v_mapping.target_schema, v_mapping.target_table,
                v_mapping.edge_type
            ) INTO v_edges;
        END IF;
        source_table := v_mapping.source_schema || '.' || v_mapping.source_table;
        nodes_synced := 0;
        edges_synced := v_edges;
        RETURN NEXT;
    END LOOP;

    UPDATE pdb_mapped_refresh_state rs SET failures = 0, retry_after = NULL
     WHERE rs.graph_id = (SELECT m.graph_id FROM pdb_mapped_graph_mappings m
                           WHERE m.graph_name = p_graph_name LIMIT 1)
       AND rs.failures <> 0;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_graph_refresh_body(TEXT) FROM PUBLIC;

-- ============================================================================
-- pdb_mapped_graph_auto_register(graph, schemas[])
--
-- Scans pg_constraint for foreign keys within/across the given schemas,
-- registers every table as a node, and every FK as an edge. One call.
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_graph_auto_register(
    p_graph_name TEXT,
    p_schemas    TEXT[] DEFAULT ARRAY['public']
)
RETURNS TABLE(
    total_tables     INTEGER,
    total_fks        INTEGER,
    total_nodes      BIGINT,
    total_edges      BIGINT,
    skipped_tables   TEXT[]
)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_tbl            RECORD;
    v_fk             RECORD;
    v_pk_cols        TEXT[];
    v_n_tables       INTEGER := 0;
    v_n_fks          INTEGER := 0;
    v_n_nodes        BIGINT := 0;
    v_n_edges        BIGINT := 0;
    v_synced_nodes   BIGINT;
    v_synced_edges   BIGINT;
    v_why            TEXT;
    v_col            TEXT;
    v_skipped        TEXT[] := ARRAY[]::TEXT[];
    v_skipped_oids   OID[] := ARRAY[]::OID[];
BEGIN
    -- Register every table and view in the given schemas
    FOR v_tbl IN
        SELECT n.nspname AS schema_name, c.relname AS table_name, c.oid AS relid,
               c.relkind
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = ANY(p_schemas)
          AND c.relkind IN ('r', 'v', 'm', 'p')
        ORDER BY n.nspname, c.relname
    LOOP
        -- Determine PK columns: either pg_index.primary or fall back to first column
        SELECT ARRAY(
            SELECT a.attname
            FROM pg_index i
            JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
            WHERE i.indrelid = v_tbl.relid AND i.indisprimary
            ORDER BY array_position(i.indkey::int[], a.attnum)
        ) INTO v_pk_cols;

        IF array_length(v_pk_cols, 1) IS NULL THEN
            -- Views and tables without PK: fall back to the first column named 'id'
            -- or the first column. Not ideal but permits initial discovery.
            SELECT ARRAY[a.attname] INTO v_pk_cols
            FROM pg_attribute a
            WHERE a.attrelid = v_tbl.relid AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY CASE WHEN a.attname = 'id' THEN 0 ELSE 1 END, a.attnum
            LIMIT 1;
        END IF;

        IF v_pk_cols IS NULL OR array_length(v_pk_cols, 1) IS NULL THEN
            CONTINUE;  -- No usable id column; skip
        END IF;

        -- A key registration would refuse skips the table, with a warning,
        -- so one table does not stop the run: the same tests
        -- pdb_mapped_graph_create makes (_pdb_mapped_key_types_stable,
        -- _pdb_mapped_identity_covers), asked without raising.
        v_why := NULL;
        v_col := _pdb_mapped_key_type_miss(v_tbl.relid, v_pk_cols);
        IF v_col IS NOT NULL THEN
            v_why := format('key column "%s" has type %s, which cannot key a mapped graph',
                            v_col, (SELECT a.atttypid::regtype FROM pg_attribute a
                                     WHERE a.attrelid = v_tbl.relid AND a.attname = v_col));
        ELSE
            v_col := _pdb_mapped_identity_miss(v_tbl.relid, v_pk_cols);
            IF v_col IS NOT NULL THEN
                v_why := format('its replica identity does not cover key column "%s"', v_col);
            END IF;
        END IF;
        IF v_why IS NOT NULL THEN
            RAISE WARNING 'pdb_mapped_graph_auto_register skipped "%": %',
                v_tbl.relid::regclass, v_why
                USING HINT = 'Register it with pdb_mapped_graph_create once its key can key a graph.';
            v_skipped := v_skipped || v_tbl.relid::regclass::text;
            v_skipped_oids := v_skipped_oids || v_tbl.relid;
            CONTINUE;
        END IF;

        -- No EXCEPTION WHEN others wrapper for any other error: each one
        -- would open a subtransaction per table, a cost that grows with the
        -- schema.  auto_register callers who need per-table error
        -- resilience should call pdb_mapped_graph_create() individually.
        SELECT nodes_synced INTO v_synced_nodes
        FROM pdb_mapped_graph_create(
            p_graph_name,
            v_tbl.schema_name || '.' || v_tbl.table_name,
            v_pk_cols
        );
        v_n_tables := v_n_tables + 1;
        v_n_nodes := v_n_nodes + COALESCE(v_synced_nodes, 0);
    END LOOP;

    -- Refresh planner stats on pdb_mapped_node_map before edge sync. Without
    -- this, the planner sees pre-insert stats (often near-empty) and picks
    -- pathological nested loops for composite-PK FKs. ANALYZE here is O(map
    -- size) sampling, so its cost scales with the map size, not the full table.
    ANALYZE pdb_mapped_node_map;

    -- Register every FK as an edge (uses pg_constraint — handles cross-schema)
    FOR v_fk IN
        SELECT
            ns_from.nspname  AS src_schema,
            cl_from.relname  AS src_table,
            ns_to.nspname    AS tgt_schema,
            cl_to.relname    AS tgt_table,
            (SELECT ARRAY(
                SELECT a.attname
                FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
                JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum
                ORDER BY k.ord
             )) AS fk_cols,
            c.conname AS constraint_name,
            c.conrelid AS src_oid,
            c.confrelid AS tgt_oid
        FROM pg_constraint c
        JOIN pg_class cl_from ON cl_from.oid = c.conrelid
        JOIN pg_namespace ns_from ON ns_from.oid = cl_from.relnamespace
        JOIN pg_class cl_to ON cl_to.oid = c.confrelid
        JOIN pg_namespace ns_to ON ns_to.oid = cl_to.relnamespace
        WHERE c.contype = 'f'
          AND ns_from.nspname = ANY(p_schemas)
          AND ns_to.nspname   = ANY(p_schemas)
        ORDER BY ns_from.nspname, cl_from.relname, c.conname
    LOOP
        -- A foreign key from or to a skipped table has no node source.
        IF v_fk.src_oid = ANY (v_skipped_oids) OR v_fk.tgt_oid = ANY (v_skipped_oids) THEN
            RAISE WARNING 'pdb_mapped_graph_auto_register skipped foreign key "%" of "%": "%" was skipped',
                v_fk.constraint_name, v_fk.src_oid::regclass,
                CASE WHEN v_fk.src_oid = ANY (v_skipped_oids) THEN v_fk.src_oid ELSE v_fk.tgt_oid END::regclass;
            CONTINUE;
        END IF;
        -- No EXCEPTION wrapper — see node-loop note above.
        SELECT pdb_mapped_graph_add_relation(
            p_graph_name,
            v_fk.src_schema || '.' || v_fk.src_table,
            v_fk.fk_cols,
            v_fk.tgt_schema || '.' || v_fk.tgt_table,
            upper(v_fk.constraint_name)
        ) INTO v_synced_edges;
        v_n_fks := v_n_fks + 1;
        v_n_edges := v_n_edges + COALESCE(v_synced_edges, 0);
    END LOOP;

    total_tables := v_n_tables;
    total_fks    := v_n_fks;
    total_nodes  := v_n_nodes;
    total_edges  := v_n_edges;
    skipped_tables := v_skipped;
    RETURN NEXT;
END $$;
COMMENT ON FUNCTION pdb_mapped_graph_auto_register(TEXT, TEXT[]) IS
'Registers every table, view and materialized view in p_schemas as a node source keyed on
its primary key (or, without one, a column named id, else its first column), and every
foreign key between them as a relationship type.  A table whose key cannot key a graph (a
type registration refuses, or a key its replica identity does not cover) is skipped with
a WARNING, with the foreign keys from or to it; skipped_tables lists them.  Any other
error stops the run.';

-- ============================================================================
-- pdb_mapped_graph_drop(graph_name)
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_graph_drop(p_graph_name TEXT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id INTEGER;
BEGIN
    -- Exempt from the mapped write guard (027_mapped_write_guard.sql).
    -- Dropping a registered graph deliberately removes its synced nodes and
    -- edges; there is no write to lose, because the graph itself is going
    -- away.  Without this the guard refuses drop() outright.
    SET LOCAL plexaridb.mapped_sync_in_progress = 'on';

    SELECT g.graph_id INTO v_graph_id
    FROM pdb_graphs g WHERE g.graph_name = p_graph_name;
    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Mapped graph "%" does not exist', p_graph_name;
    END IF;
    -- The owner, or a superuser, whose drop also clears a graph whose owner
    -- role is gone.
    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m WHERE m.graph_id = v_graph_id)
       AND NOT _pdb_mapped_owns(v_graph_id)
       AND NOT (SELECT r.rolsuper FROM pg_roles r WHERE r.rolname = current_user) THEN
        PERFORM _pdb_mapped_owner_check(v_graph_id);
    END IF;

    -- A topology graph's anchors go first, so the tables are free again.
    PERFORM _pdb_mapped_anchor_drop(v_graph_id, a.anchor_oid, NULL)
       FROM (SELECT DISTINCT m.anchor_oid FROM pdb_mapped_graph_mappings m
              WHERE m.graph_id = v_graph_id AND m.anchor_oid IS NOT NULL) a;

    -- The default graph is never dropped, and its rows may not all be this
    -- registration's: only what the map names goes, and the graph stays.
    IF v_graph_id = 1 THEN
        -- pdb-edge-delete-ok: the edges of the registration's own nodes.
        DELETE FROM pdb_edges_topology e
         WHERE e.from_node IN (SELECT m.node_id FROM pdb_mapped_node_map m WHERE m.graph_id = 1)
            OR e.to_node IN (SELECT m.node_id FROM pdb_mapped_node_map m WHERE m.graph_id = 1);
        DELETE FROM pdb_nodes n
         WHERE n.node_id IN (SELECT m.node_id FROM pdb_mapped_node_map m WHERE m.graph_id = 1);
        DELETE FROM pdb_mapped_node_map WHERE graph_id = 1;
        DELETE FROM pdb_mapped_graph_mappings WHERE graph_name = p_graph_name;
        PERFORM _pdb_mapped_release_owner(1);
        PERFORM _pdb_vchange_drop_all(1);
        RETURN;
    END IF;

    -- pdb-edge-delete-ok: dropping the whole graph. Every edge in it goes,
    -- user-created ones included -- that is what "drop" means, and the
    -- caller asked for it explicitly by name.
    DELETE FROM pdb_edges_topology e
     WHERE EXISTS (SELECT 1 FROM pdb_nodes n
                   WHERE n.graph_id = v_graph_id
                     AND (e.from_node = n.node_id OR e.to_node = n.node_id));
    -- pdb-edge-delete-ok: same drop, second sweep for edges whose endpoints
    -- were already gone.
    DELETE FROM pdb_edges_topology WHERE graph_id = v_graph_id;
    DELETE FROM pdb_nodes WHERE graph_id = v_graph_id;
    DELETE FROM pdb_mapped_node_map WHERE graph_id = v_graph_id;
    DELETE FROM pdb_mapped_graph_mappings WHERE graph_name = p_graph_name;
    PERFORM _pdb_mapped_release_owner(v_graph_id);
    PERFORM pdb_drop_graph(p_graph_name);
    -- The change-log triggers go with the graph: left behind, they would warn
    -- at every write to the user's tables.  Last, because dropping one keeps
    -- everyone from the table until the transaction ends, and the deletes
    -- above can take long.
    PERFORM _pdb_vchange_drop_all(v_graph_id);
END $$;

-- ============================================================================
-- pdb_mapped_graph_set_owner(graph, role) -- a superuser's reassignment
-- ============================================================================
-- A graph whose owner role was dropped refuses every refresh until a
-- superuser names a new owner.  REASSIGN OWNED does not move it.
CREATE OR REPLACE FUNCTION pdb_mapped_graph_set_owner(p_graph_name TEXT, p_role REGROLE)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_graph_id INTEGER;
BEGIN
    IF NOT COALESCE((SELECT r.rolsuper FROM pg_roles r WHERE r.rolname = current_user), false) THEN
        RAISE EXCEPTION 'only a superuser sets a mapped graph''s owner'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    SELECT m.graph_id INTO v_graph_id FROM pdb_mapped_graph_mappings m
     WHERE m.graph_name = p_graph_name LIMIT 1;
    IF v_graph_id IS NULL THEN
        RAISE EXCEPTION 'Mapped graph "%" does not exist', p_graph_name;
    END IF;
    INSERT INTO pdb_mapped_graph_owner (graph_id, owner_oid, owner_name)
    VALUES (v_graph_id, p_role::oid, (SELECT r.rolname FROM pg_roles r WHERE r.oid = p_role::oid))
    ON CONFLICT (graph_id) DO UPDATE
       SET owner_oid = EXCLUDED.owner_oid, owner_name = EXCLUDED.owner_name;
    UPDATE pdb_mapped_refresh_state rs SET failures = 0, retry_after = NULL
     WHERE rs.graph_id = v_graph_id;
END $$;

COMMENT ON FUNCTION pdb_mapped_graph_set_owner(TEXT, REGROLE) IS
'Make a role the owner of a mapped graph: its refreshes read the sources as that role. Superuser only; recovers a graph whose owner role was dropped.';

-- ============================================================================
-- Sources of topology and mapped graphs
-- ============================================================================
-- A topology graph's source, by the rules every one of them meets: named by
-- schema, a table, the caller's own, and no policy that binds its owner or
-- the graph's: FORCE ROW LEVEL SECURITY would hide rows from the owner the
-- writes run as, and a policy on the role that owns the graph's tables would
-- hide nodes from the graph itself.  Other row security is applied at read
-- (tam_external.c).  A join table carries none (its caller refuses it).
CREATE OR REPLACE FUNCTION _pdb_topology_source(p_source TEXT)
RETURNS OID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts TEXT[];
    v_oid   OID;
    v_rel   pg_class%ROWTYPE;
BEGIN
    v_parts := parse_ident(p_source);
    IF array_length(v_parts, 1) <> 2 THEN
        RAISE EXCEPTION 'name the source as schema.table, not "%"', p_source
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_oid := to_regclass(quote_ident(v_parts[1]) || '.' || quote_ident(v_parts[2]));
    IF v_oid IS NULL THEN
        RAISE EXCEPTION 'Source "%" does not exist', p_source
            USING ERRCODE = 'undefined_table';
    END IF;
    SELECT * INTO v_rel FROM pg_class c WHERE c.oid = v_oid;

    IF v_rel.relkind NOT IN ('r', 'p') THEN
        RAISE EXCEPTION 'a topology graph reads a table, and "%" is not one', p_source
            USING ERRCODE = 'wrong_object_type';
    END IF;
    IF (v_rel.relrowsecurity AND v_rel.relforcerowsecurity) OR EXISTS (
        SELECT 1 FROM pg_partition_tree(v_oid) t JOIN pg_class c ON c.oid = t.relid
        WHERE c.relrowsecurity AND c.relforcerowsecurity
    ) THEN
        RAISE EXCEPTION 'row security is forced on "%" for its owner, and a topology graph writes and syncs it as the owner', p_source
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Stop forcing row security on the table for its owner, then register it.';
    END IF;
    IF v_rel.relrowsecurity AND NOT EXISTS (
        SELECT 1 FROM pg_class m JOIN pg_roles r ON r.oid = m.relowner
        WHERE m.oid = 'pdb_mapped_node_map'::regclass
          AND (r.rolsuper OR r.rolbypassrls OR pg_has_role(m.relowner, v_rel.relowner, 'USAGE'))
    ) THEN
        RAISE EXCEPTION 'row security on "%" would apply to the role that owns the graph''s tables', p_source
            USING ERRCODE = 'feature_not_supported',
                  DETAIL = 'That role reads the graph''s keys and keeps it in step; a policy on it would hide nodes from the graph itself.';
    END IF;
    IF NOT pg_has_role(current_user, v_rel.relowner, 'MEMBER') THEN
        RAISE EXCEPTION 'only the owner of "%" may register it as a topology graph', p_source
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN v_oid;
END $$;

-- A sync reads its source as the role running it and takes a row it does not
-- see for one deleted: under a policy that restricts that role it would drop
-- the nodes and relationships the policy hides, so it refuses.  Every
-- function that reads a source to sync the graph calls this first
-- (scripts/check-topology-row-security.sh).
CREATE OR REPLACE FUNCTION _pdb_mapped_source_whole(p_rel REGCLASS)
RETURNS VOID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_rel IS NOT NULL AND row_security_active(p_rel) THEN
        RAISE EXCEPTION 'row security on % applies to %, so a sync would drop the rows its policies hide',
            p_rel, current_user
            USING ERRCODE = 'insufficient_privilege',
                  HINT = 'Sync as the table''s owner or a role that bypasses row security; the janitor does.';
    END IF;
END $$;

-- ----------------------------------------------------------------------------
-- A source is addressed by its OID, not its name
--
-- A mapping keeps the schema and table it was registered under as its
-- identity: the mapping, the node map and the change log are keyed by them,
-- and a rename leaves them as they were.  The table itself is source_oid.  So
-- a renamed table keeps syncing, and a table created under the old name is
-- never read.  No sync builds a relation from a mapping's names
-- (scripts/check-mapped-source-oid.sh).
-- ----------------------------------------------------------------------------

-- The relation a registration names, resolved once: refused when it is not a
-- kind a sync can read, when the graph holds this name for another relation
-- (the table registered under it was renamed or dropped), or when the graph
-- holds this relation under another name.
CREATE OR REPLACE FUNCTION _pdb_mapped_register_oid(p_graph_name TEXT, p_schema TEXT, p_table TEXT)
RETURNS OID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_oid   OID := to_regclass(format('%I.%I', p_schema, p_table));
    v_rel   pg_class%ROWTYPE;
    v_held  RECORD;
BEGIN
    IF v_oid IS NULL THEN
        RAISE EXCEPTION 'Source "%.%" does not exist', p_schema, p_table
            USING ERRCODE = 'undefined_table';
    END IF;
    SELECT * INTO v_rel FROM pg_class c WHERE c.oid = v_oid;
    IF v_rel.relkind NOT IN ('r', 'p', 'v', 'm', 'f') THEN
        RAISE EXCEPTION '"%.%" is not a table, view or foreign table', p_schema, p_table
            USING ERRCODE = 'wrong_object_type';
    END IF;
    IF v_rel.relpersistence = 't' THEN
        RAISE EXCEPTION '"%.%" is a temporary table, which a refresh in another session cannot read',
            p_schema, p_table
            USING ERRCODE = 'wrong_object_type';
    END IF;

    SELECT m.source_oid INTO v_held FROM pdb_mapped_graph_mappings m
     WHERE m.graph_name = p_graph_name AND m.source_schema = p_schema
       AND m.source_table = p_table AND m.source_oid IS DISTINCT FROM v_oid
     LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION '%.% in graph "%" is the table registered under that name, which is now %',
            p_schema, p_table, p_graph_name,
            COALESCE((SELECT c.oid::regclass::text FROM pg_class c WHERE c.oid = v_held.source_oid),
                     'dropped')
            USING ERRCODE = 'duplicate_object',
                  HINT = 'A renamed source keeps syncing under the name it was registered with. '
                         'To register this table instead, drop the graph with '
                         'pdb_mapped_graph_drop() and register it again.';
    END IF;

    SELECT m.source_schema, m.source_table INTO v_held FROM pdb_mapped_graph_mappings m
     WHERE m.graph_name = p_graph_name AND m.source_oid = v_oid
       AND (m.source_schema, m.source_table) IS DISTINCT FROM (p_schema, p_table)
     LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION '%.% is registered in graph "%" as %.%, the name it had then',
            p_schema, p_table, p_graph_name, v_held.source_schema, v_held.source_table
            USING ERRCODE = 'duplicate_object',
                  HINT = 'Name it as it was registered.';
    END IF;
    RETURN v_oid;
END $$;

-- Refuse a node key the source table's replica identity does not cover.
-- Logical decoding writes a deleted row as its replica identity only: the
-- primary key by default, the columns of a REPLICA IDENTITY USING INDEX,
-- every column under REPLICA IDENTITY FULL, none under NOTHING.  A key
-- column outside it reads null in the decoded delete, so the WAL apply
-- worker (pdb_wal_apply_worker.c) could not tell which node the delete
-- removes, and the node would stay.  A view or foreign table is never
-- decoded and has no replica identity, so only tables are checked.
-- The first key column the identity does not cover, or NULL when it covers
-- them all.
CREATE OR REPLACE FUNCTION _pdb_mapped_identity_miss(p_oid OID, p_columns TEXT[])
RETURNS TEXT
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rel     RECORD;
    v_missing TEXT;
BEGIN
    SELECT c.relkind, c.relreplident INTO v_rel FROM pg_class c WHERE c.oid = p_oid;
    IF v_rel.relkind NOT IN ('r', 'p') OR v_rel.relreplident = 'f' THEN
        RETURN NULL;
    END IF;
    -- The identity's columns are the key columns of its index (not an
    -- INCLUDE column, which the decoded delete does not carry).
    SELECT k INTO v_missing FROM unnest(p_columns) k
     WHERE NOT EXISTS (
         SELECT 1 FROM pg_index i
           JOIN pg_attribute a ON a.attrelid = i.indrelid
          WHERE i.indrelid = p_oid
            AND a.attname = k
            AND a.attnum = ANY ((i.indkey::int2[])[0:i.indnkeyatts - 1])
            AND CASE v_rel.relreplident
                    WHEN 'd' THEN i.indisprimary
                    WHEN 'i' THEN i.indisreplident
                    ELSE false
                END)
     LIMIT 1;
    RETURN v_missing;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_identity_miss(OID, TEXT[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION _pdb_mapped_identity_covers(p_oid OID, p_columns TEXT[])
RETURNS VOID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_missing TEXT := _pdb_mapped_identity_miss(p_oid, p_columns);
BEGIN
    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'the replica identity of "%" does not cover key column "%"',
            p_oid::regclass, v_missing
            USING ERRCODE = 'invalid_table_definition',
                  DETAIL = 'A deleted row is decoded as its replica identity only, so a key column outside it reads null and the delete could not find its node.',
                  HINT = 'Key the graph on the primary key, make the key columns the table''s REPLICA IDENTITY USING INDEX, or set REPLICA IDENTITY FULL.';
    END IF;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_identity_covers(OID, TEXT[]) FROM PUBLIC;

-- Whether a column of this type may key a mapped graph.  A row's key
-- travels as text, and three writers spell it: the change triggers
-- (_pdb_vchange_key_expr: jsonb for a built-in type, the output function
-- for any other), the WAL apply worker (the output function, under the
-- worker's settings) and the sync that fills the node map (a cast to text,
-- under the caller's settings).  A change is matched to its node by
-- comparing that text, so the three must agree for every value.  They do
-- for the integer types, numeric, text, varchar, uuid and enums, and for a
-- domain over one of them, which is spelled as its base.  They do not for
-- the rest: a timestamp reads '2026-01-01T10:00:00' from jsonb and
-- '2026-01-01 10:00:00' from the output function, a date or timestamptz
-- follows DateStyle or TimeZone, a float follows extra_float_digits, a
-- char(n) keeps its padding in jsonb and loses it in a cast to text, a
-- boolean is 'true' from jsonb and 't' from its output function, and
-- nothing here can show that another type's output reads the same
-- everywhere.
CREATE OR REPLACE FUNCTION _pdb_mapped_key_type_ok(p_type OID)
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_type OID := p_type;
    v_kind CHAR;
BEGIN
    LOOP
        SELECT t.typtype INTO v_kind FROM pg_type t WHERE t.oid = v_type;
        EXIT WHEN v_kind IS DISTINCT FROM 'd';
        SELECT t.typbasetype INTO v_type FROM pg_type t WHERE t.oid = v_type;
    END LOOP;
    RETURN v_kind = 'e'
        OR v_type IN ('pg_catalog.int2'::pg_catalog.regtype, 'pg_catalog.int4'::pg_catalog.regtype,
                      'pg_catalog.int8'::pg_catalog.regtype, 'pg_catalog.numeric'::pg_catalog.regtype,
                      'pg_catalog.text'::pg_catalog.regtype, 'pg_catalog.varchar'::pg_catalog.regtype,
                      'pg_catalog.uuid'::pg_catalog.regtype);
END $$;

-- The first key column whose type _pdb_mapped_key_type_ok does not
-- admit, or NULL when it admits them all.
CREATE OR REPLACE FUNCTION _pdb_mapped_key_type_miss(p_oid OID, p_columns TEXT[])
RETURNS TEXT
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT a.attname::text
      FROM pg_attribute a
     WHERE a.attrelid = p_oid AND a.attname = ANY (p_columns)
       AND a.attnum > 0 AND NOT a.attisdropped
       AND NOT _pdb_mapped_key_type_ok(a.atttypid)
     ORDER BY a.attnum
     LIMIT 1
$$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_key_type_miss(OID, TEXT[]) FROM PUBLIC;

-- Refuse a key column whose type _pdb_mapped_key_type_ok does not admit.
-- Every registration that makes a node mapping calls it, the C one
-- included (mapped_graph_register.c); pdb_mapped_graph_auto_register
-- asks _pdb_mapped_key_type_miss first and skips the table instead.
CREATE OR REPLACE FUNCTION _pdb_mapped_key_types_stable(p_oid OID, p_columns TEXT[])
RETURNS VOID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_col TEXT := _pdb_mapped_key_type_miss(p_oid, p_columns);
BEGIN
    IF v_col IS NOT NULL THEN
        RAISE EXCEPTION 'key column "%" of "%" has type %, which cannot key a mapped graph',
            v_col, p_oid::regclass,
            (SELECT a.atttypid::regtype FROM pg_attribute a
              WHERE a.attrelid = p_oid AND a.attname = v_col)
            USING ERRCODE = 'invalid_table_definition',
                  DETAIL = 'A change is matched to its node by the key''s text, and the change triggers, the WAL apply worker and the sync spell this type''s text differently, so a deleted row could keep its node or a row could get two.',
                  HINT = 'Key the graph on an integer, numeric, text, varchar, uuid or enum column.';
    END IF;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_key_types_stable(OID, TEXT[]) FROM PUBLIC;

-- A source row's pgvector columns as lists of floats.  jsonb renders a
-- vector or halfvec by its output function, a string, which Cypher's vector
-- functions cannot score; this fragment, appended to a properties
-- expression with ||, replaces each such column's value by its float4[]
-- (halfvec through vector; pgvector defines both casts).  The type is named
-- through pgvector's schema from pg_extension, never the search_path.
-- p_cols: the property columns, or NULL for every column; p_skip: the key
-- columns, left out as the expression leaves them out.  '' when the source
-- has no such column or pgvector is not installed.  topology mode's C
-- (ext_props_expr) builds the same fragment.
CREATE OR REPLACE FUNCTION _pdb_mapped_vector_props(p_source OID, p_alias TEXT, p_cols TEXT[],
                                                      p_skip TEXT[])
RETURNS TEXT
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(' OPERATOR(pg_catalog.||) pg_catalog.jsonb_build_object('
                    || string_agg(format('%L, pg_catalog.to_jsonb(%I.%I::%I.vector::pg_catalog.float4[])',
                                         a.attname, p_alias, a.attname, n.nspname), ', ' ORDER BY a.attnum)
                    || ')', '')
      FROM pg_catalog.pg_attribute a
      JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
      JOIN pg_catalog.pg_extension e ON e.extname = 'vector' AND e.extnamespace = t.typnamespace
      JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
     WHERE a.attrelid = p_source AND a.attnum > 0 AND NOT a.attisdropped
       AND t.typname IN ('vector', 'halfvec')
       AND (p_cols IS NULL OR a.attname = ANY (p_cols))
       AND NOT (a.attname = ANY (COALESCE(p_skip, '{}')))
$$;

-- The relation a mapping of graph p_graph_id registered as p_schema.p_table,
-- by its OID, as a name a statement can read now: refused when that relation
-- is gone, and when row security restricts the caller on it.  A sync builds
-- its read from this name and calls _pdb_mapped_source_held after it.
CREATE OR REPLACE FUNCTION _pdb_mapped_source_rel(p_graph_id INTEGER, p_schema TEXT, p_table TEXT)
RETURNS TEXT
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_oids OID[];
BEGIN
    SELECT array_agg(DISTINCT m.source_oid) INTO v_oids FROM pdb_mapped_graph_mappings m
     WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema AND m.source_table = p_table;
    IF v_oids IS NULL THEN
        RAISE EXCEPTION 'No mapping for %.% in graph %', p_schema, p_table, p_graph_id
            USING ERRCODE = 'undefined_object';
    END IF;
    IF cardinality(v_oids) <> 1 OR v_oids[1] IS NULL OR NOT EXISTS (
        SELECT 1 FROM pg_class c WHERE c.oid = v_oids[1]
           AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND c.relpersistence <> 't')
    THEN
        RAISE EXCEPTION 'the source registered as %.% is gone', p_schema, p_table
            USING ERRCODE = 'undefined_table',
                  HINT = CASE WHEN _pdb_mapped_is_topology(p_graph_id)
                              THEN 'Remove it with pdb_mapped_source_unregister().'
                              ELSE 'Drop the graph with pdb_mapped_graph_drop() and register its sources again.' END;
    END IF;
    PERFORM _pdb_mapped_anchor_held(p_graph_id, p_schema, p_table);
    PERFORM _pdb_mapped_source_whole(v_oids[1]::regclass);
    RETURN v_oids[1]::regclass::text;
END $$;

-- After a read built from _pdb_mapped_source_rel's name: the name still
-- names the mapping's relation.  A schema renamed between the two, with
-- another table now at the name, raises, and the transaction takes back what
-- the read wrote.
CREATE OR REPLACE FUNCTION _pdb_mapped_source_held(p_graph_id INTEGER, p_schema TEXT, p_table TEXT,
                                                     p_name TEXT)
RETURNS VOID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF to_regclass(p_name) IS DISTINCT FROM (
        SELECT m.source_oid FROM pdb_mapped_graph_mappings m
         WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema
           AND m.source_table = p_table LIMIT 1)
    THEN
        RAISE EXCEPTION 'the source registered as %.% was renamed while a sync read it', p_schema, p_table
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  HINT = 'Run the refresh again.';
    END IF;
END $$;

-- ============================================================================
-- The anchor of a topology source
--
-- A topology graph reads its values from tables whose catalog entries know
-- nothing of it.  Each source table of a topology graph has an anchor: a view
-- in plexaridb_sources over the columns the graph reads (keys, foreign keys,
-- listed properties), WITH (security_invoker) and WHERE false, so it returns
-- no row to anyone.  Through it PostgreSQL itself refuses a DROP TABLE, a
-- DROP COLUMN or an ALTER COLUMN TYPE that would break the graph:
--
--   - with CASCADE, the anchor goes too, and _pdb_mapped_forget_dropped
--     takes the source out of the graph in the same transaction (its nodes,
--     its relationships, the relations into it), or, when only listed
--     property columns went, the properties;
--   - a column rename is allowed, and _pdb_mapped_follow_renames renames it
--     in the mappings: the anchor binds each of its columns by number, so it
--     tells which column a name meant.  A property keeps the name Cypher
--     reads it by, as a view's column does;
--   - an intended change to a mapped column goes between
--     pdb_mapped_source_release and pdb_mapped_source_bind, in one
--     transaction.
--
-- A read, a sync and a bind refuse a source whose anchor is gone (released
-- and not bound, or dropped while event triggers did not fire), so a change
-- the event triggers missed is an error, not a wrong answer.  The anchor's
-- own functions are in mapped_graph_owner.c.
-- ============================================================================

CREATE OR REPLACE FUNCTION _pdb_mapped_is_topology(p_graph_id INTEGER)
RETURNS BOOLEAN
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_id = p_graph_id AND m.mapping_type = 'node'
                      AND m.storage = 'topology');
$$;

-- The columns of a source's anchor, and the name of each: its key columns
-- (a join table's from and to columns), the foreign-key columns of its
-- relations, then its listed properties under their property names, each
-- column once.  A property that is also a key is anchored as the key.
CREATE OR REPLACE FUNCTION _pdb_mapped_anchor_spec(
    p_graph_id INTEGER, p_schema TEXT, p_table TEXT,
    OUT names TEXT[], OUT columns TEXT[])
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_dup TEXT;
BEGIN
    WITH m AS MATERIALIZED (
        SELECT * FROM pdb_mapped_graph_mappings m
         WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema
           AND m.source_table = p_table
    ), c AS (
        SELECT u.col AS name, u.col, 1 AS rank, u.ord
          FROM m, unnest(COALESCE(m.id_columns, ARRAY[m.id_column])) WITH ORDINALITY AS u(col, ord)
         WHERE m.mapping_type = 'node' OR m.from_table IS NOT NULL
        UNION ALL
        SELECT u.col, u.col, 2, u.ord
          FROM m, unnest(COALESCE(m.fk_columns, ARRAY[m.fk_column])) WITH ORDINALITY AS u(col, ord)
         WHERE m.mapping_type = 'edge'
        UNION ALL
        SELECT u.name, u.col, 3, u.ord
          FROM m, unnest(m.properties_columns, COALESCE(m.properties_sources, m.properties_columns))
                  WITH ORDINALITY AS u(name, col, ord)
         WHERE m.mapping_type = 'node' AND m.properties_columns IS NOT NULL
    ), d AS (
        SELECT DISTINCT ON (c.col) c.name, c.col, c.rank, c.ord
          FROM c WHERE c.col IS NOT NULL
         ORDER BY c.col, c.rank, c.ord
    )
    SELECT COALESCE(array_agg(d.name ORDER BY d.rank, d.ord, d.col), '{}'),
           COALESCE(array_agg(d.col ORDER BY d.rank, d.ord, d.col), '{}')
      INTO names, columns
      FROM d;
    SELECT n INTO v_dup FROM unnest(names) n GROUP BY n HAVING count(*) > 1 LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'two columns of %.% that a topology graph reads would both be named "%"',
            p_schema, p_table, v_dup
            USING ERRCODE = 'duplicate_column',
                  DETAIL = 'A property keeps the name it was registered under when its column is renamed, and another column the graph reads now has that name.',
                  HINT = 'Rename the column back, or remove the source with pdb_mapped_source_unregister() and register it again.';
    END IF;
END $$;

-- Anchors no mapping holds, and the table each is over: left by a restore
-- that brought back the views without their graphs, they still block DDL on
-- those tables.
CREATE OR REPLACE FUNCTION pdb_mapped_anchors_orphaned()
RETURNS TABLE(anchor REGCLASS, source REGCLASS)
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT c.oid::regclass,
           (SELECT d.refobjid::regclass
              FROM pg_rewrite r
              JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = r.oid
                              AND d.refclassid = 'pg_class'::regclass AND d.refobjid <> c.oid
             WHERE r.ev_class = c.oid
             LIMIT 1)
      FROM pg_class c
     WHERE c.relnamespace = 'plexaridb_sources'::regnamespace AND c.relkind = 'v'
       AND NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m WHERE m.anchor_oid = c.oid)
     ORDER BY c.oid;
$$;

COMMENT ON FUNCTION pdb_mapped_anchors_orphaned() IS
'The anchors in plexaridb_sources that no topology graph holds, as a restore without the graphs leaves them, and the table each is over. They block DROP TABLE and some ALTER TABLE on it; pdb_mapped_anchors_drop_orphaned() removes them.';

CREATE OR REPLACE FUNCTION pdb_mapped_anchors_drop_orphaned()
RETURNS INTEGER
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_anchor REGCLASS;
    v_n      INTEGER := 0;
BEGIN
    FOR v_anchor IN
        SELECT o.anchor FROM pdb_mapped_anchors_orphaned() o
          JOIN pg_class c ON c.oid = o.anchor
         WHERE pg_has_role(current_user, c.relowner, 'USAGE')
    LOOP
        PERFORM _pdb_mapped_anchor_drop(NULL, v_anchor::oid, NULL);
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;

COMMENT ON FUNCTION pdb_mapped_anchors_drop_orphaned() IS
'Drop the anchors no topology graph holds that the caller may drop (a superuser, or a role with the anchor owner''s privileges). Returns how many.';

-- Make a source's anchor anew from its mappings, drop the one it had, and
-- record the new one on every mapping of the source.  An orphaned anchor over
-- the same table is dropped first.  NULL when the source has no mapping.
CREATE OR REPLACE FUNCTION _pdb_mapped_anchor_set(p_graph_id INTEGER, p_schema TEXT, p_table TEXT)
RETURNS OID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_source OID;
    v_old    OID;
    v_spec   RECORD;
    v_orphan REGCLASS;
    v_new    OID;
BEGIN
    SELECT m.source_oid, m.anchor_oid INTO v_source, v_old
      FROM pdb_mapped_graph_mappings m
     WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema AND m.source_table = p_table
     ORDER BY m.anchor_oid NULLS LAST
     LIMIT 1;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    SELECT * INTO v_spec FROM _pdb_mapped_anchor_spec(p_graph_id, p_schema, p_table);
    FOR v_orphan IN SELECT o.anchor FROM pdb_mapped_anchors_orphaned() o
                     WHERE o.source = v_source AND o.anchor::oid IS DISTINCT FROM v_old LOOP
        PERFORM _pdb_mapped_anchor_drop(NULL, v_orphan::oid, NULL);
    END LOOP;
    v_new := _pdb_mapped_anchor_put(p_graph_id, v_source, v_spec.names, v_spec.columns, v_old);
    UPDATE pdb_mapped_graph_mappings m SET anchor_oid = v_new
     WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema AND m.source_table = p_table;
    RETURN v_new;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_anchor_set(INTEGER, TEXT, TEXT) FROM PUBLIC;

-- A sync or a refresh of a topology graph's source refuses one without its
-- anchor: what the graph reads is no longer held, and a change to it may have
-- gone unseen.
CREATE OR REPLACE FUNCTION _pdb_mapped_anchor_held(p_graph_id INTEGER, p_schema TEXT, p_table TEXT)
RETURNS VOID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF _pdb_mapped_is_topology(p_graph_id) AND NOT EXISTS (
        SELECT 1 FROM pdb_mapped_graph_mappings m
          JOIN pg_class c ON c.oid = m.anchor_oid
         WHERE m.graph_id = p_graph_id AND m.source_schema = p_schema
           AND m.source_table = p_table)
    THEN
        RAISE EXCEPTION 'the source %.% of topology graph "%" has no anchor', p_schema, p_table,
            (SELECT m.graph_name FROM pdb_mapped_graph_mappings m WHERE m.graph_id = p_graph_id LIMIT 1)
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  DETAIL = 'It was released and not bound again, or its anchor was dropped while event triggers did not fire, so a change to the columns the graph reads may have gone unseen.',
                  HINT = 'Bind it again with pdb_mapped_source_bind(), or remove it with pdb_mapped_source_unregister().';
    END IF;
END $$;

-- The change-log triggers of one source of a graph, dropped when the table is
-- still there.
CREATE OR REPLACE FUNCTION _pdb_mapped_drop_change_triggers(p_graph_id INTEGER, p_schema TEXT,
                                                              p_table TEXT, p_source OID)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_rel  TEXT := (SELECT c.oid::regclass::text FROM pg_class c WHERE c.oid = p_source);
    v_trg  TEXT := '_pdb_vchange_' || p_graph_id || '_' || replace(p_schema, '"', '') || '_'
                   || replace(p_table, '"', '');
    v_suf  TEXT;
BEGIN
    IF v_rel IS NULL THEN
        RETURN;
    END IF;
    FOREACH v_suf IN ARRAY ARRAY['', '_ins', '_upd', '_del'] LOOP
        IF EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgrelid = p_source AND t.tgname = v_trg || v_suf) THEN
            EXECUTE format('DROP TRIGGER %I ON %s', v_trg || v_suf, v_rel);
        END IF;
    END LOOP;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_drop_change_triggers(INTEGER, TEXT, TEXT, OID) FROM PUBLIC;

-- Remove mappings from a topology graph: the relationships of their types,
-- and for a node source its nodes, its keys and every relationship to or
-- from them.  Direct deletes under the sync's exemption, as
-- pdb_mapped_graph_drop does, never the topology write path, which would
-- delete the source's rows.  A table left with no mapping loses its anchor
-- and change triggers; one left with some gets an anchor without the
-- removed columns.  The caller checks who may.
CREATE OR REPLACE FUNCTION _pdb_mapped_mappings_forget(p_graph_id INTEGER, p_mappings INTEGER[])
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
SET plexaridb.mapped_sync_in_progress = 'on'
AS $$
DECLARE
    v_tables JSONB;
    v_t      RECORD;
BEGIN
    IF NOT COALESCE((SELECT r.rolsuper FROM pg_roles r WHERE r.rolname = current_user), false) THEN
        PERFORM _pdb_mapped_owner_check(p_graph_id);
    END IF;
    SELECT COALESCE(jsonb_agg(DISTINCT jsonb_build_object(
               'source_schema', m.source_schema, 'source_table', m.source_table,
               'source_oid', m.source_oid, 'anchor_oid', m.anchor_oid)), '[]')
      INTO v_tables
      FROM pdb_mapped_graph_mappings m
     WHERE m.graph_id = p_graph_id AND m.mapping_id = ANY (p_mappings);

    -- pdb-edge-delete-ok: the relationships of a removed node source's nodes
    -- leave the graph with them.
    DELETE FROM pdb_edges_topology e
     WHERE e.from_node IN (SELECT k.node_id FROM pdb_mapped_node_map k
                            JOIN pdb_mapped_graph_mappings m
                              ON m.graph_id = k.graph_id AND m.source_schema = k.source_schema
                             AND m.source_table = k.source_table AND m.mapping_type = 'node'
                           WHERE k.graph_id = p_graph_id AND m.mapping_id = ANY (p_mappings))
        OR e.to_node IN (SELECT k.node_id FROM pdb_mapped_node_map k
                          JOIN pdb_mapped_graph_mappings m
                            ON m.graph_id = k.graph_id AND m.source_schema = k.source_schema
                           AND m.source_table = k.source_table AND m.mapping_type = 'node'
                         WHERE k.graph_id = p_graph_id AND m.mapping_id = ANY (p_mappings));
    -- pdb-edge-delete-ok: a removed relation's type belongs to it alone in
    -- this graph (_pdb_mapped_reserve_edge_type), so its edges go.
    DELETE FROM pdb_edges_topology e
     WHERE e.graph_id = p_graph_id
       AND e.edge_type_id IN (SELECT t.type_id FROM pdb_edge_type_counts t
                               JOIN pdb_mapped_graph_mappings m ON m.edge_type = t.edge_type
                              WHERE m.graph_id = p_graph_id AND m.mapping_id = ANY (p_mappings)
                                AND m.mapping_type = 'edge');
    DELETE FROM pdb_nodes n
     WHERE n.node_id IN (SELECT k.node_id FROM pdb_mapped_node_map k
                          JOIN pdb_mapped_graph_mappings m
                            ON m.graph_id = k.graph_id AND m.source_schema = k.source_schema
                           AND m.source_table = k.source_table AND m.mapping_type = 'node'
                         WHERE k.graph_id = p_graph_id AND m.mapping_id = ANY (p_mappings));
    DELETE FROM pdb_mapped_node_map k
     USING pdb_mapped_graph_mappings m
     WHERE m.graph_id = k.graph_id AND m.source_schema = k.source_schema
       AND m.source_table = k.source_table AND m.mapping_type = 'node'
       AND k.graph_id = p_graph_id AND m.mapping_id = ANY (p_mappings);
    DELETE FROM pdb_mapped_graph_mappings m
     WHERE m.graph_id = p_graph_id AND m.mapping_id = ANY (p_mappings);

    FOR v_t IN SELECT * FROM jsonb_to_recordset(v_tables)
                    AS t(source_schema TEXT, source_table TEXT, source_oid OID, anchor_oid OID) LOOP
        IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_id = p_graph_id AND m.source_schema = v_t.source_schema
                      AND m.source_table = v_t.source_table) THEN
            -- A table dropped in the same statement is removed in its own turn.
            IF EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = v_t.source_oid) THEN
                PERFORM _pdb_mapped_anchor_set(p_graph_id, v_t.source_schema, v_t.source_table);
            END IF;
        ELSE
            PERFORM _pdb_mapped_anchor_drop(p_graph_id, v_t.anchor_oid, NULL);
            PERFORM _pdb_mapped_drop_change_triggers(p_graph_id, v_t.source_schema,
                                                       v_t.source_table, v_t.source_oid);
        END IF;
    END LOOP;
    PERFORM _pdb_mapped_release_owner(p_graph_id);
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_mappings_forget(INTEGER, INTEGER[]) FROM PUBLIC;

-- The mappings that go with a source: its own, the relations into it, and the
-- join tables onto it.
CREATE OR REPLACE FUNCTION _pdb_mapped_source_mappings(p_graph_id INTEGER, p_schema TEXT, p_table TEXT)
RETURNS INTEGER[]
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT array_agg(m.mapping_id ORDER BY m.mapping_id)
      FROM pdb_mapped_graph_mappings m
     WHERE m.graph_id = p_graph_id
       AND ((m.source_schema = p_schema AND m.source_table = p_table)
            OR (m.mapping_type = 'edge' AND m.target_schema = p_schema AND m.target_table = p_table)
            OR (m.from_schema = p_schema AND m.from_table = p_table));
$$;

-- A source named by a caller as schema.table, the name it was registered
-- under, in a topology graph the caller may change: the graph's owner (or a
-- superuser) and, with p_member, a member of the role owning the table.
CREATE OR REPLACE FUNCTION _pdb_mapped_source_arg(
    p_graph_name TEXT, p_source TEXT, p_member BOOLEAN,
    OUT graph_id INTEGER, OUT source_schema TEXT, OUT source_table TEXT,
    OUT source_oid OID, OUT anchor_oid OID)
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts TEXT[] := parse_ident(p_source);
    v_owner OID;
BEGIN
    IF array_length(v_parts, 1) <> 2 THEN
        RAISE EXCEPTION 'name the source as schema.table, not "%"', p_source
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    SELECT m.graph_id, m.source_schema, m.source_table, m.source_oid, m.anchor_oid
      INTO graph_id, source_schema, source_table, source_oid, anchor_oid
      FROM pdb_mapped_graph_mappings m
     WHERE m.graph_name = p_graph_name AND m.source_schema = v_parts[1]
       AND m.source_table = v_parts[2]
     ORDER BY m.anchor_oid NULLS LAST
     LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION '"%" is not a source of graph "%"', p_source, p_graph_name
            USING ERRCODE = 'undefined_object';
    END IF;
    IF NOT _pdb_mapped_is_topology(graph_id) THEN
        RAISE EXCEPTION 'graph "%" copies its sources, and only a topology graph''s source is held this way',
            p_graph_name
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Drop the graph with pdb_mapped_graph_drop() instead.';
    END IF;
    IF NOT COALESCE((SELECT r.rolsuper FROM pg_roles r WHERE r.rolname = current_user), false) THEN
        PERFORM _pdb_mapped_owner_check(graph_id);
        SELECT c.relowner INTO v_owner FROM pg_class c WHERE c.oid = source_oid;
        IF p_member AND v_owner IS NOT NULL AND NOT pg_has_role(current_user, v_owner, 'MEMBER') THEN
            RAISE EXCEPTION 'only a member of the role owning "%" may change how graph "%" holds it',
                p_source, p_graph_name
                USING ERRCODE = 'insufficient_privilege';
        END IF;
    END IF;
END $$;

-- ============================================================================
-- pdb_mapped_source_unregister(graph, source): one source leaves the graph
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_source_unregister(p_graph_name TEXT, p_source TEXT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src RECORD;
BEGIN
    SELECT * INTO v_src FROM _pdb_mapped_source_arg(p_graph_name, p_source, false);
    PERFORM _pdb_mapped_mappings_forget(
        v_src.graph_id,
        _pdb_mapped_source_mappings(v_src.graph_id, v_src.source_schema, v_src.source_table));
END $$;

COMMENT ON FUNCTION pdb_mapped_source_unregister(TEXT, TEXT) IS
'Remove one source table from a topology graph: its nodes, its relationships, the relations and join tables onto it, and its anchor. The table and its rows stay. p_source is schema.table as it was registered. It can be registered again.';

-- ============================================================================
-- pdb_mapped_source_release / pdb_mapped_source_bind: an intended change
--
--   BEGIN;
--   SELECT pdb_mapped_source_release('g', 's.person');
--   ALTER TABLE s.person ALTER COLUMN city TYPE varchar(80);
--   SELECT pdb_mapped_source_bind('g', 's.person');
--   COMMIT;
--
-- Release drops the anchor, so PostgreSQL lets the change through; bind checks
-- the table against the graph and makes the anchor again.  A transaction that
-- releases and does not bind fails at commit.
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_source_release(p_graph_name TEXT, p_source TEXT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src RECORD;
BEGIN
    SELECT * INTO v_src FROM _pdb_mapped_source_arg(p_graph_name, p_source, true);
    PERFORM _pdb_mapped_anchor_drop(v_src.graph_id, v_src.anchor_oid, v_src.source_oid);
    UPDATE pdb_mapped_graph_mappings m SET anchor_oid = NULL
     WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
       AND m.source_table = v_src.source_table;
END $$;

COMMENT ON FUNCTION pdb_mapped_source_release(TEXT, TEXT) IS
'Let a change to the columns a topology graph reads from a source through: drops the source''s anchor until pdb_mapped_source_bind(), which the same transaction must call. p_source is schema.table as it was registered.';

CREATE OR REPLACE FUNCTION pdb_mapped_source_bind(p_graph_name TEXT, p_source TEXT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src  RECORD;
    v_m    pdb_mapped_graph_mappings%ROWTYPE;
    v_col  TEXT;
    v_gone TEXT[];
    v_kind CHAR;
BEGIN
    SELECT * INTO v_src FROM _pdb_mapped_source_arg(p_graph_name, p_source, true);
    SELECT c.relkind INTO v_kind FROM pg_class c WHERE c.oid = v_src.source_oid;
    IF v_kind IS NULL OR v_kind NOT IN ('r', 'p') THEN
        RAISE EXCEPTION 'the source registered as %.% is gone', v_src.source_schema, v_src.source_table
            USING ERRCODE = 'undefined_table',
                  HINT = 'Remove it with pdb_mapped_source_unregister().';
    END IF;
    FOR v_m IN SELECT * FROM pdb_mapped_graph_mappings m
                WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
                  AND m.source_table = v_src.source_table
                ORDER BY m.mapping_id LOOP
        -- Keys, a join table's two ends, and foreign keys must all be there.
        SELECT c INTO v_col
          FROM unnest(COALESCE(v_m.id_columns, '{}') || COALESCE(v_m.fk_columns, '{}')) c
         WHERE NOT EXISTS (SELECT 1 FROM pg_attribute a
                            WHERE a.attrelid = v_src.source_oid AND a.attname = c
                              AND a.attnum > 0 AND NOT a.attisdropped)
         LIMIT 1;
        IF FOUND THEN
            RAISE EXCEPTION 'column "%" of %.%, which graph "%" reads as a key, no longer exists',
                v_col, v_src.source_schema, v_src.source_table, p_graph_name
                USING ERRCODE = 'undefined_column',
                      HINT = 'Remove the source with pdb_mapped_source_unregister() and register it again.';
        END IF;
        IF v_m.mapping_type = 'node' THEN
            -- A node is found by its key's text, so a key of a new type would
            -- give every node a new identity.
            SELECT k.c INTO v_col
              FROM unnest(v_m.id_columns, v_m.key_types) AS k(c, t)
              JOIN pg_attribute a ON a.attrelid = v_src.source_oid AND a.attname = k.c
             WHERE k.t IS NOT NULL AND a.atttypid <> k.t
             LIMIT 1;
            IF FOUND THEN
                RAISE EXCEPTION 'the key column "%" of %.% changed type', v_col,
                    v_src.source_schema, v_src.source_table
                    USING ERRCODE = 'datatype_mismatch',
                          DETAIL = 'A node is found by its key''s text, so a key of another type would give every node a new identity.',
                          HINT = 'Remove the source with pdb_mapped_source_unregister() and register it again, which numbers its nodes anew.';
            END IF;
            IF NOT _pdb_mapped_key_unique(v_src.source_oid, v_m.id_columns) THEN
                RAISE EXCEPTION 'a topology graph needs a unique index on the key columns of %.%',
                    v_src.source_schema, v_src.source_table
                    USING ERRCODE = 'invalid_table_definition';
            END IF;
            -- A listed property whose column is gone leaves the graph.
            SELECT array_agg(p.name ORDER BY p.ord) INTO v_gone
              FROM unnest(v_m.properties_columns, COALESCE(v_m.properties_sources, v_m.properties_columns))
                   WITH ORDINALITY AS p(name, col, ord)
             WHERE NOT EXISTS (SELECT 1 FROM pg_attribute a
                                WHERE a.attrelid = v_src.source_oid AND a.attname = p.col
                                  AND a.attnum > 0 AND NOT a.attisdropped);
            IF v_gone IS NOT NULL THEN
                PERFORM _pdb_mapped_drop_properties(v_m.mapping_id, v_gone);
            END IF;
        ELSIF v_m.from_table IS NOT NULL THEN
            PERFORM _pdb_join_side_of(p_graph_name, v_src.source_oid, v_m.id_columns,
                                      v_m.from_schema, v_m.from_table);
            PERFORM _pdb_join_side_of(p_graph_name, v_src.source_oid, v_m.fk_columns,
                                      v_m.target_schema, v_m.target_table);
        END IF;
    END LOOP;
    PERFORM _pdb_mapped_anchor_set(v_src.graph_id, v_src.source_schema, v_src.source_table);
END $$;

COMMENT ON FUNCTION pdb_mapped_source_bind(TEXT, TEXT) IS
'Hold a released topology source again: checks that its keys and foreign keys are there, its key types unchanged and its key unique, drops listed properties whose column is gone (with a notice), and makes its anchor. p_source is schema.table as it was registered.';

-- Listed properties leave a node mapping, by the names Cypher reads them by.
CREATE OR REPLACE FUNCTION _pdb_mapped_drop_properties(p_mapping_id INTEGER, p_names TEXT[])
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_m pdb_mapped_graph_mappings%ROWTYPE;
BEGIN
    SELECT * INTO v_m FROM pdb_mapped_graph_mappings m WHERE m.mapping_id = p_mapping_id;
    UPDATE pdb_mapped_graph_mappings m
       SET properties_columns = COALESCE((SELECT array_agg(p.name ORDER BY p.ord)
                                            FROM unnest(m.properties_columns,
                                                        COALESCE(m.properties_sources, m.properties_columns))
                                                 WITH ORDINALITY AS p(name, col, ord)
                                           WHERE p.name <> ALL (p_names)), '{}'),
           properties_sources = COALESCE((SELECT array_agg(p.col ORDER BY p.ord)
                                            FROM unnest(m.properties_columns,
                                                        COALESCE(m.properties_sources, m.properties_columns))
                                                 WITH ORDINALITY AS p(name, col, ord)
                                           WHERE p.name <> ALL (p_names)), '{}')
     WHERE m.mapping_id = p_mapping_id;
    RAISE NOTICE 'label "%" of graph "%" no longer has the propert% %, whose column% of %.% % gone',
        v_m.label_expr, v_m.graph_name,
        CASE WHEN cardinality(p_names) = 1 THEN 'y' ELSE 'ies' END,
        array_to_string(p_names, ', '),
        CASE WHEN cardinality(p_names) = 1 THEN '' ELSE 's' END,
        v_m.source_schema, v_m.source_table,
        CASE WHEN cardinality(p_names) = 1 THEN 'is' ELSE 'are' END;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_drop_properties(INTEGER, TEXT[]) FROM PUBLIC;

-- At commit: a released source was bound again (or removed).
CREATE OR REPLACE FUNCTION _pdb_mapped_anchor_bound()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                WHERE m.mapping_id = NEW.mapping_id AND m.anchor_oid IS NULL) THEN
        RAISE EXCEPTION 'the source %.% of graph "%" was released and not bound again',
            NEW.source_schema, NEW.source_table, NEW.graph_name
            USING ERRCODE = 'object_not_in_prerequisite_state',
                  HINT = 'Call pdb_mapped_source_bind() after the change to the table, in the same transaction.';
    END IF;
    RETURN NULL;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_anchor_bound() FROM PUBLIC;

DROP TRIGGER IF EXISTS pdb_mapped_anchor_bound ON pdb_mapped_graph_mappings;
CREATE CONSTRAINT TRIGGER pdb_mapped_anchor_bound
    AFTER UPDATE OF anchor_oid ON pdb_mapped_graph_mappings
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (OLD.anchor_oid IS NOT NULL AND NEW.anchor_oid IS NULL)
    EXECUTE FUNCTION _pdb_mapped_anchor_bound();

-- ----------------------------------------------------------------------------
-- The drop handler
--
-- A copying graph's mappings forget a dropped source's OID, which may in time
-- be another relation's, so a sync of it refuses (_pdb_mapped_source_rel).
-- A topology graph follows the drop in the same transaction:
--
--   - the source table dropped: the source leaves the graph;
--   - its anchor dropped by DROP COLUMN ... CASCADE: a key column or a join
--     table's column takes the source out; a foreign-key column takes out the
--     relations that read it; listed property columns leave the label, and
--     the anchor is made again without them;
--   - its anchor dropped by itself: refused.
--
-- It runs as the extension's owner, since the role dropping a table need not
-- reach the graph's tables.  A failure raises, so the DROP is undone rather
-- than leave a graph serving what its table no longer holds.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION _pdb_mapped_forget_dropped()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src   RECORD;
    v_cols  TEXT[];
    v_ids   INTEGER[];
    v_props TEXT[];
    v_m     RECORD;
    v_rels  OID[];      -- the relations dropped whole
BEGIN
    IF to_regclass('pdb_mapped_graph_mappings') IS NULL THEN
        RETURN;     -- the extension itself is being dropped
    END IF;
    IF _pdb_mapped_anchor_internal() THEN
        RETURN;     -- an anchor function replacing or removing an anchor
    END IF;
    SELECT COALESCE(array_agg(d.objid), '{}') INTO v_rels
      FROM pg_event_trigger_dropped_objects() d
     WHERE d.classid = 'pg_class'::regclass AND d.objsubid = 0;

    -- Only where there is one: an UPDATE of no row still locks the table until
    -- the transaction ends, and the WAL apply worker waits for that lock.
    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                WHERE NOT _pdb_mapped_is_topology(m.graph_id)
                  AND m.source_oid = ANY (v_rels)) THEN
        UPDATE pdb_mapped_graph_mappings m SET source_oid = NULL
         WHERE NOT _pdb_mapped_is_topology(m.graph_id)
           AND m.source_oid = ANY (v_rels);
    END IF;

    FOR v_src IN
        SELECT DISTINCT m.graph_id, m.graph_name, m.source_schema, m.source_table,
               m.source_oid, m.anchor_oid
          FROM pdb_mapped_graph_mappings m
         WHERE _pdb_mapped_is_topology(m.graph_id)
           AND (m.source_oid = ANY (v_rels)
                OR m.anchor_oid = ANY (v_rels))
         ORDER BY m.graph_id, m.source_schema, m.source_table
    LOOP
        -- Removed already with an earlier source of this statement.
        CONTINUE WHEN NOT EXISTS (
            SELECT 1 FROM pdb_mapped_graph_mappings m
             WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
               AND m.source_table = v_src.source_table);
        v_ids := NULL;
        IF v_src.source_oid = ANY (v_rels) THEN
            v_ids := _pdb_mapped_source_mappings(v_src.graph_id, v_src.source_schema,
                                                   v_src.source_table);
            RAISE NOTICE '%.% was dropped, and its nodes and relationships left graph "%"',
                v_src.source_schema, v_src.source_table, v_src.graph_name;
            PERFORM _pdb_mapped_mappings_forget(v_src.graph_id, v_ids);
            CONTINUE;
        END IF;

        SELECT array_agg(d.address_names[3]) INTO v_cols
          FROM pg_event_trigger_dropped_objects() d
         WHERE d.classid = 'pg_class'::regclass AND d.objid = v_src.source_oid AND d.objsubid > 0;
        IF v_cols IS NULL THEN
            RAISE EXCEPTION 'the view dropped is the anchor of %.%, a source of topology graph "%"',
                v_src.source_schema, v_src.source_table, v_src.graph_name
                USING ERRCODE = 'dependent_objects_still_exist',
                      HINT = 'Release it with pdb_mapped_source_release() around a change to the table, or remove the source with pdb_mapped_source_unregister().';
        END IF;

        -- A key column, or a join table's column: the source goes.
        IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
                      AND m.source_table = v_src.source_table
                      AND (m.mapping_type = 'node' OR m.from_table IS NOT NULL)
                      AND COALESCE(m.id_columns, '{}') || COALESCE(m.fk_columns, '{}') && v_cols) THEN
            v_ids := _pdb_mapped_source_mappings(v_src.graph_id, v_src.source_schema,
                                                   v_src.source_table);
            RAISE NOTICE 'a key column of %.% was dropped, and its nodes and relationships left graph "%"',
                v_src.source_schema, v_src.source_table, v_src.graph_name;
            PERFORM _pdb_mapped_mappings_forget(v_src.graph_id, v_ids);
            CONTINUE;
        END IF;

        -- A foreign-key column: the relations that read it go.
        SELECT array_agg(m.mapping_id) INTO v_ids FROM pdb_mapped_graph_mappings m
         WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
           AND m.source_table = v_src.source_table AND m.mapping_type = 'edge'
           AND m.from_table IS NULL AND COALESCE(m.fk_columns, '{}') && v_cols;
        IF v_ids IS NOT NULL THEN
            RAISE NOTICE 'a foreign-key column of %.% was dropped, and the % relationships left graph "%"',
                v_src.source_schema, v_src.source_table,
                (SELECT string_agg(m.edge_type, ', ' ORDER BY m.edge_type)
                   FROM pdb_mapped_graph_mappings m WHERE m.mapping_id = ANY (v_ids)),
                v_src.graph_name;
            PERFORM _pdb_mapped_mappings_forget(v_src.graph_id, v_ids);
        END IF;

        -- Listed property columns: the properties go.
        FOR v_m IN SELECT m.mapping_id,
                          (SELECT array_agg(p.name ORDER BY p.ord)
                             FROM unnest(m.properties_columns,
                                         COALESCE(m.properties_sources, m.properties_columns))
                                  WITH ORDINALITY AS p(name, col, ord)
                            WHERE p.col = ANY (v_cols)) AS gone
                     FROM pdb_mapped_graph_mappings m
                    WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
                      AND m.source_table = v_src.source_table AND m.mapping_type = 'node'
                      AND m.properties_columns IS NOT NULL LOOP
            IF v_m.gone IS NOT NULL THEN
                PERFORM _pdb_mapped_drop_properties(v_m.mapping_id, v_m.gone);
            END IF;
        END LOOP;
        -- The anchor went with the column; make it again over what is left.
        IF NOT EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                         JOIN pg_class c ON c.oid = m.anchor_oid
                        WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
                          AND m.source_table = v_src.source_table) THEN
            PERFORM _pdb_mapped_anchor_set(v_src.graph_id, v_src.source_schema, v_src.source_table);
        END IF;
    END LOOP;
EXCEPTION
    -- A privilege refusal, a cancel, a serialization failure and its own
    -- refusal go as they are.
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN dependent_objects_still_exist THEN RAISE;
    WHEN others THEN
        RAISE EXCEPTION 'a topology graph could not follow the drop: %', SQLERRM
            USING ERRCODE = SQLSTATE,
                  HINT = 'Remove the source first with pdb_mapped_source_unregister(), or drop the graph with pdb_mapped_graph_drop().';
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_forget_dropped() FROM PUBLIC;

DROP EVENT TRIGGER IF EXISTS pdb_mapped_forget_dropped;
CREATE EVENT TRIGGER pdb_mapped_forget_dropped ON sql_drop
    EXECUTE FUNCTION _pdb_mapped_forget_dropped();

-- ----------------------------------------------------------------------------
-- The rename handler
--
-- After an ALTER TABLE on a topology source, each column the anchor holds is
-- looked up by its number: one renamed is renamed in the mappings (a key,
-- a foreign key, the column a listed property reads), and the anchor is made
-- again under the new names.  A property keeps the name Cypher reads it by.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION _pdb_mapped_follow_renames()
RETURNS event_trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_src   RECORD;
    v_names TEXT[];     -- the anchor's columns
    v_cols  TEXT[];     -- and the name each source column has now
BEGIN
    IF to_regclass('pdb_mapped_graph_mappings') IS NULL THEN
        RETURN;
    END IF;
    FOR v_src IN
        SELECT DISTINCT m.graph_id, m.source_schema, m.source_table, m.source_oid, m.anchor_oid
          FROM pdb_mapped_graph_mappings m
          JOIN pg_event_trigger_ddl_commands() c
            ON c.classid = 'pg_class'::regclass AND c.objid = m.source_oid
         WHERE c.command_tag = 'ALTER TABLE' AND m.anchor_oid IS NOT NULL
         ORDER BY m.graph_id, m.source_schema, m.source_table
    LOOP
        SELECT array_agg(a.name), array_agg(att.attname::text) INTO v_names, v_cols
          FROM _pdb_mapped_anchor_columns(v_src.anchor_oid) a
          JOIN pg_attribute att ON att.attrelid = v_src.source_oid AND att.attnum = a.attnum;
        CONTINUE WHEN v_names IS NULL;
        -- A key or a foreign key is held under its own name, a listed
        -- property under the property's (or, when it is also a key, the
        -- key's).  The mapping changes only where a name moved.
        WITH n AS (
            SELECT m.mapping_id,
                   (SELECT array_agg(COALESCE(v_cols[array_position(v_names, c)], c) ORDER BY o)
                      FROM unnest(m.id_columns) WITH ORDINALITY AS u(c, o)) AS id_columns,
                   COALESCE(v_cols[array_position(v_names, m.id_column)], m.id_column) AS id_column,
                   (SELECT array_agg(COALESCE(v_cols[array_position(v_names, c)], c) ORDER BY o)
                      FROM unnest(m.fk_columns) WITH ORDINALITY AS u(c, o)) AS fk_columns,
                   COALESCE(v_cols[array_position(v_names, m.fk_column)], m.fk_column) AS fk_column,
                   (SELECT array_agg(COALESCE(v_cols[array_position(v_names, p)], v_cols[array_position(v_names, s)], s) ORDER BY o)
                      FROM unnest(m.properties_columns,
                                  COALESCE(m.properties_sources, m.properties_columns))
                           WITH ORDINALITY AS u(p, s, o)) AS properties_sources
              FROM pdb_mapped_graph_mappings m
             WHERE m.graph_id = v_src.graph_id AND m.source_schema = v_src.source_schema
               AND m.source_table = v_src.source_table
        )
        UPDATE pdb_mapped_graph_mappings m
           SET id_columns = n.id_columns, id_column = n.id_column,
               fk_columns = n.fk_columns, fk_column = n.fk_column,
               properties_sources = n.properties_sources
          FROM n
         WHERE m.mapping_id = n.mapping_id
           AND (m.id_columns, m.id_column, m.fk_columns, m.fk_column,
                COALESCE(m.properties_sources, m.properties_columns))
               IS DISTINCT FROM
               (n.id_columns, n.id_column, n.fk_columns, n.fk_column, n.properties_sources);
        IF FOUND THEN
            PERFORM _pdb_mapped_anchor_set(v_src.graph_id, v_src.source_schema, v_src.source_table);
        END IF;
    END LOOP;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_follow_renames() FROM PUBLIC;

DROP EVENT TRIGGER IF EXISTS pdb_mapped_follow_renames;
CREATE EVENT TRIGGER pdb_mapped_follow_renames ON ddl_command_end
    WHEN TAG IN ('ALTER TABLE')
    EXECUTE FUNCTION _pdb_mapped_follow_renames();

-- ============================================================================
-- pdb_mapped_graph_create_topology: a graph that reads your table
--
-- The store keeps the connections and the node keys.  n.name reads the source
-- row by key, under the statement's snapshot, as the caller.  p_source is
-- schema.table: the name is resolved here and kept as an OID.
-- ============================================================================

-- A label of a topology graph has no values in the store, so nothing may be
-- derived from them there: a typed column would read as null for every node.
-- Held in both directions: this refuses a graph over a label that has one, and
-- the trigger below refuses one on a label that has a graph.
CREATE OR REPLACE FUNCTION _pdb_topology_label_free(p_label TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT NOT EXISTS (SELECT 1 FROM pdb_store_node_columns c WHERE c.node_type = p_label)
       AND NOT EXISTS (SELECT 1 FROM pdb_store_node_indexes i WHERE i.node_type = p_label)
       AND NOT EXISTS (SELECT 1 FROM pdb_store_hot_properties h WHERE h.node_type = p_label)
       AND NOT EXISTS (SELECT 1 FROM pdb_declared_constraints d
                       WHERE d.entity = 'node' AND d.label = p_label);
$$;
REVOKE EXECUTE ON FUNCTION _pdb_topology_label_free(TEXT) FROM PUBLIC;

-- One side of a join table: the target is a node source of this topology graph,
-- and these columns are its key, column by column.  The sync joins on text, so
-- two types that compare equal in SQL can still miss: 5.0 finds no 5.
CREATE OR REPLACE FUNCTION _pdb_join_side(
    p_graph_name TEXT,
    p_source     OID,
    p_columns    TEXT[],
    p_target     TEXT,
    OUT side_schema TEXT,
    OUT side_table  TEXT
)
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    SELECT s.schema_name, s.table_name INTO side_schema, side_table
    FROM _pdb_split_qualified(p_target) s;
    PERFORM _pdb_join_side_of(p_graph_name, p_source, p_columns, side_schema, side_table);
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_join_side(TEXT, OID, TEXT[], TEXT) FROM PUBLIC;

-- The same, for a target named as the graph's mapping names it.
CREATE OR REPLACE FUNCTION _pdb_join_side_of(
    p_graph_name TEXT,
    p_source     OID,
    p_columns    TEXT[],
    side_schema  TEXT,
    side_table   TEXT
)
RETURNS VOID
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_map pdb_mapped_graph_mappings%ROWTYPE;
    v_col TEXT;
    p_target TEXT := side_schema || '.' || side_table;
BEGIN
    SELECT * INTO v_map FROM pdb_mapped_graph_mappings m
     WHERE m.graph_name = p_graph_name AND m.mapping_type = 'node' AND m.storage = 'topology'
       AND m.source_schema = side_schema AND m.source_table = side_table;
    IF NOT FOUND THEN
        RAISE EXCEPTION '"%" is not a node source of topology graph "%"', p_target, p_graph_name
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF cardinality(p_columns) IS DISTINCT FROM cardinality(v_map.id_columns) THEN
        RAISE EXCEPTION 'columns % do not match the key % of "%"', p_columns, v_map.id_columns, p_target
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    SELECT u.c INTO v_col
      FROM unnest(p_columns, v_map.id_columns) AS u(c, k)
      LEFT JOIN pg_attribute a ON a.attrelid = p_source AND a.attname = u.c AND NOT a.attisdropped
      LEFT JOIN pg_attribute t ON t.attrelid = v_map.source_oid AND t.attname = u.k AND NOT t.attisdropped
     WHERE a.atttypid IS DISTINCT FROM t.atttypid
        -- a numeric's text carries its scale: 5 and 5.00 are different keys
        OR (t.atttypid = 'pg_catalog.numeric'::pg_catalog.regtype
            AND a.atttypmod IS DISTINCT FROM t.atttypmod)
     LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'column "%" is not of the type of the key it names on "%"', v_col, p_target
            USING ERRCODE = 'datatype_mismatch',
                  DETAIL = 'A relationship is found by comparing key text, so the types, and a numeric''s scale, must be the same.';
    END IF;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_join_side_of(TEXT, OID, TEXT[], TEXT, TEXT) FROM PUBLIC;

-- ============================================================================
-- pdb_mapped_graph_add_join_table: each row of a table is one relationship
--
-- A table holding two foreign keys and little else is a relationship per row.
-- Registered as a node it would add a node a row and make every hop two, so it
-- is registered as edges: no node, no key map row, one store entry each way.
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_graph_add_join_table(
    p_graph_name         TEXT,
    p_source             TEXT,
    p_from_columns       TEXT[],
    p_from_target        TEXT,
    p_to_columns         TEXT[],
    p_to_target          TEXT,
    p_edge_type          TEXT,
    p_other_columns_stay BOOLEAN DEFAULT false
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_oid      OID := _pdb_topology_source(p_source);
    v_parts    TEXT[] := parse_ident(p_source);
    v_graph_id INTEGER;
    v_from     RECORD;
    v_to       RECORD;
    v_left     TEXT;
    v_mapping  INTEGER;
    v_synced   BIGINT;
BEGIN
    -- A row of a join table is a relationship, and no map ties one to its
    -- row, so a policy on the table could not be applied to it.
    IF (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid = v_oid) OR EXISTS (
        SELECT 1 FROM pg_partition_tree(v_oid) t JOIN pg_class c ON c.oid = t.relid
        WHERE c.relrowsecurity
    ) THEN
        RAISE EXCEPTION 'row security is on for "%", and a topology graph cannot apply it to a join table''s relationships', p_source
            USING ERRCODE = 'feature_not_supported',
                  DETAIL = 'Each row is a relationship, and the graph keeps no map from a relationship to its row.';
    END IF;
    IF cardinality(p_from_columns) IS NULL OR cardinality(p_from_columns) = 0
       OR cardinality(p_to_columns) IS NULL OR cardinality(p_to_columns) = 0 THEN
        RAISE EXCEPTION 'a join table names the columns of both ends'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    SELECT * INTO v_from FROM _pdb_join_side(p_graph_name, v_oid, p_from_columns, p_from_target);
    SELECT * INTO v_to FROM _pdb_join_side(p_graph_name, v_oid, p_to_columns, p_to_target);
    SELECT g.graph_id INTO v_graph_id FROM pdb_graphs g WHERE g.graph_name = p_graph_name;
    PERFORM _pdb_mapped_claim_owner(v_graph_id);

    -- Change triggers are named by table, and a change log key means one thing
    -- for a table: here a from key, for a node source a row's own.
    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
                WHERE m.graph_name = p_graph_name AND m.source_schema = v_parts[1]
                  AND m.source_table = v_parts[2]) THEN
        RAISE EXCEPTION '"%" already has a role in graph "%"', p_source, p_graph_name
            USING ERRCODE = 'duplicate_object';
    END IF;
    PERFORM _pdb_mapped_register_oid(p_graph_name, v_parts[1], v_parts[2]);

    -- Nothing else in a row reaches the graph, and r.since reads null with no
    -- error.  A refusal at read time could not be made reliable, as keys(r) and
    -- r[$k] escape it, so this is the registrant's to accept, once, here.
    SELECT string_agg(a.attname::text, ', ' ORDER BY a.attnum) INTO v_left
      FROM pg_attribute a
     WHERE a.attrelid = v_oid AND a.attnum > 0 AND NOT a.attisdropped
       AND a.attname::text <> ALL (p_from_columns || p_to_columns);
    IF v_left IS NOT NULL AND NOT p_other_columns_stay THEN
        RAISE EXCEPTION 'a relationship from a join table reads no column, and "%" holds %', p_source, v_left
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Pass p_other_columns_stay => true to accept that, or register the table as a node.';
    END IF;

    PERFORM _pdb_mapped_reserve_edge_type(p_graph_name, v_graph_id, p_edge_type);

    INSERT INTO pdb_mapped_graph_mappings
        (graph_name, graph_id, mapping_type, source_schema, source_table,
         id_column, id_columns, fk_column, fk_columns,
         target_schema, target_table, edge_type, from_schema, from_table, source_oid)
    VALUES
        (p_graph_name, v_graph_id, 'edge', v_parts[1], v_parts[2],
         p_from_columns[1], p_from_columns, p_to_columns[1], p_to_columns,
         v_to.side_schema, v_to.side_table, p_edge_type,
         v_from.side_schema, v_from.side_table, v_oid)
    RETURNING mapping_id INTO v_mapping;
    PERFORM _pdb_mapped_anchor_set(v_graph_id, v_parts[1], v_parts[2]);

    v_synced := _pdb_mapped_as_owner(p_graph_name, 'sync_join', ARRAY[v_mapping::text])::bigint;

    -- A graph that logs its changes logs this table's too.
    IF EXISTS (SELECT 1 FROM pdb_mapped_refresh_state rs WHERE rs.graph_id = v_graph_id) THEN
        PERFORM pdb_mapped_graph_install_triggers(p_graph_name);
    END IF;
    RETURN v_synced;
END $$;

COMMENT ON FUNCTION pdb_mapped_graph_add_join_table(TEXT, TEXT, TEXT[], TEXT, TEXT[], TEXT, TEXT, BOOLEAN) IS
'Register a table of a topology graph as relationships, one edge per row from the node its from columns name to the node its to columns name. The row gets no node, so a hop is one hop. p_source is schema.table. The row''s other columns do not reach the graph: r.since reads null, and p_other_columns_stay accepts that.';

CREATE OR REPLACE FUNCTION _pdb_topology_label_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_label TEXT := to_jsonb(NEW) ->> TG_ARGV[0];
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_mapped_graph_mappings m
               WHERE m.storage = 'topology' AND m.mapping_type = 'node'
                 AND m.label_expr = v_label) THEN
        RAISE EXCEPTION 'label "%" belongs to a topology graph, whose values stay in the source table',
            v_label
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Declare the column, index or constraint on the source table.';
    END IF;
    RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_topology_label_guard() FROM PUBLIC;

DROP TRIGGER IF EXISTS pdb_topology_label_guard ON pdb_store_node_columns;
CREATE TRIGGER pdb_topology_label_guard
    BEFORE INSERT OR UPDATE ON pdb_store_node_columns
    FOR EACH ROW EXECUTE FUNCTION _pdb_topology_label_guard('node_type');
DROP TRIGGER IF EXISTS pdb_topology_label_guard ON pdb_store_node_indexes;
CREATE TRIGGER pdb_topology_label_guard
    BEFORE INSERT OR UPDATE ON pdb_store_node_indexes
    FOR EACH ROW EXECUTE FUNCTION _pdb_topology_label_guard('node_type');
DROP TRIGGER IF EXISTS pdb_topology_label_guard ON pdb_store_hot_properties;
CREATE TRIGGER pdb_topology_label_guard
    BEFORE INSERT OR UPDATE ON pdb_store_hot_properties
    FOR EACH ROW EXECUTE FUNCTION _pdb_topology_label_guard('node_type');
DROP TRIGGER IF EXISTS pdb_topology_label_guard ON pdb_declared_constraints;
CREATE TRIGGER pdb_topology_label_guard
    BEFORE INSERT OR UPDATE ON pdb_declared_constraints
    FOR EACH ROW WHEN (NEW.entity = 'node')
    EXECUTE FUNCTION _pdb_topology_label_guard('label');

-- One graph does not mix: a reader treats a graph one way, by its id.  Here
-- rather than in the create functions, so every writer of a mapping is held,
-- a plain restore's load of this table included (a load with triggers off, or
-- under session_replication_role = replica, is not held: only the table's
-- owner or a superuser can make one).
--
-- The default graph syncs only as a topology graph.  Its own nodes and a
-- copying source's would share it, and every write guard on the copied rows
-- (cypher_exec_mutate.c and 027_mapped_write_guard.sql) skips graph 1 so
-- that a write there costs no lookup: a copied row on graph 1 would be
-- writable, and the next refresh would undo the write.
CREATE OR REPLACE FUNCTION _pdb_mapped_storage_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.mapping_type = 'node' AND NEW.graph_id = 1
       AND NEW.storage IS DISTINCT FROM 'topology' THEN
        RAISE EXCEPTION 'the default graph syncs only as a topology graph: source %.% would be copied into it',
            NEW.source_schema, NEW.source_table
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Register the source in a named graph, or with pdb_mapped_graph_create_topology.';
    END IF;
    IF NEW.mapping_type = 'node' AND EXISTS (
        SELECT 1 FROM pdb_mapped_graph_mappings m
        WHERE m.graph_id = NEW.graph_id AND m.mapping_type = 'node'
          AND m.storage <> NEW.storage
    ) THEN
        RAISE EXCEPTION 'graph "%" holds its nodes one way: a copying and a topology source do not mix',
            NEW.graph_name
            USING ERRCODE = 'feature_not_supported';
    END IF;
    RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_storage_guard() FROM PUBLIC;

-- The mappings are granted to every role that registers a mapped graph, and
-- a refresh reads them as the graph's owner.  A role writes only the mappings
-- of graphs it has the owner's rights on, with the graph's own name, a source
-- it may read and that source's own anchor, and only the table's owner
-- truncates them.  The trigger's name puts it
-- before the storage guard, so a refused row is judged by nothing else.
-- The guards fire in the writer's session and read the catalogs there, so
-- each pins its search path: the writer's own path could otherwise put an
-- operator of the writer's ahead of the system's.
CREATE OR REPLACE FUNCTION _pdb_mapped_mappings_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', '_pdb_mapped_mappings_guard' LANGUAGE C
SET search_path = pg_catalog, pg_temp;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_mappings_guard() FROM PUBLIC;
DROP TRIGGER IF EXISTS aa_pdb_mapped_mappings_guard ON pdb_mapped_graph_mappings;
CREATE TRIGGER aa_pdb_mapped_mappings_guard
    BEFORE INSERT OR UPDATE OR DELETE ON pdb_mapped_graph_mappings
    FOR EACH ROW EXECUTE FUNCTION _pdb_mapped_mappings_guard();
DROP TRIGGER IF EXISTS aa_pdb_mapped_mappings_truncate_guard ON pdb_mapped_graph_mappings;
CREATE TRIGGER aa_pdb_mapped_mappings_truncate_guard
    BEFORE TRUNCATE ON pdb_mapped_graph_mappings
    FOR EACH STATEMENT EXECUTE FUNCTION _pdb_mapped_mappings_guard();

-- A graph that has an owner is renamed, renumbered or deleted only with
-- that owner's rights: its owner row goes with its row of pdb_graphs, and
-- its mappings find it by name.
CREATE OR REPLACE FUNCTION _pdb_mapped_graph_row_guard()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', '_pdb_mapped_graph_row_guard' LANGUAGE C
SET search_path = pg_catalog, pg_temp;
REVOKE EXECUTE ON FUNCTION _pdb_mapped_graph_row_guard() FROM PUBLIC;
DROP TRIGGER IF EXISTS ab_pdb_mapped_graph_row_guard ON pdb_graphs;
CREATE TRIGGER ab_pdb_mapped_graph_row_guard
    BEFORE UPDATE OR DELETE ON pdb_graphs
    FOR EACH ROW EXECUTE FUNCTION _pdb_mapped_graph_row_guard();

DROP TRIGGER IF EXISTS pdb_mapped_storage_guard ON pdb_mapped_graph_mappings;
CREATE TRIGGER pdb_mapped_storage_guard
    BEFORE INSERT OR UPDATE ON pdb_mapped_graph_mappings
    FOR EACH ROW EXECUTE FUNCTION _pdb_mapped_storage_guard();

-- Every write of the mappings reaches every backend's list of topology graphs.
CREATE OR REPLACE FUNCTION pdb_mapped_mappings_changed()
RETURNS TRIGGER
AS 'MODULE_PATHNAME', 'pdb_mapped_mappings_changed' LANGUAGE C;
REVOKE EXECUTE ON FUNCTION pdb_mapped_mappings_changed() FROM PUBLIC;
DROP TRIGGER IF EXISTS zz_pdb_mapped_mappings_changed ON pdb_mapped_graph_mappings;
CREATE TRIGGER zz_pdb_mapped_mappings_changed
    AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON pdb_mapped_graph_mappings
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_mapped_mappings_changed();

-- Does a unique index, whole and valid, cover exactly these columns?
CREATE OR REPLACE FUNCTION _pdb_mapped_key_unique(p_oid OID, p_columns TEXT[])
RETURNS BOOLEAN
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXISTS (
        SELECT 1 FROM pg_index i
        WHERE i.indrelid = p_oid AND i.indisunique AND i.indisvalid
          AND i.indpred IS NULL AND i.indexprs IS NULL
          AND (SELECT array_agg(a.attname::text ORDER BY a.attname)
               FROM pg_attribute a
               WHERE a.attrelid = p_oid AND a.attnum = ANY (i.indkey::int2[]))
              = (SELECT array_agg(c ORDER BY c) FROM unnest(p_columns) c));
$$;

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
        LOCK TABLE pdb_nodes, pdb_nodes_staging IN SHARE ROW EXCLUSIVE MODE;
        IF EXISTS (SELECT 1 FROM pdb_nodes n
                    WHERE n.graph_id = 1
                      AND NOT EXISTS (SELECT 1 FROM pdb_mapped_node_map m
                                       WHERE m.graph_id = 1 AND m.node_id = n.node_id
                                         AND m.deleted_at IS NULL))
           OR EXISTS (SELECT 1 FROM pdb_nodes_staging) THEN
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

COMMENT ON FUNCTION pdb_mapped_graph_create_topology(TEXT, TEXT, TEXT[], TEXT, TEXT[]) IS
'Register a table as a graph that keeps its connections and keys and reads its values from the source: no second copy of the rows, and a value needs no refresh. p_source is schema.table, a table with a unique index on p_id_columns and no row security.';

-- ============================================================================
-- pdb_mapped_graph_list()
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_graph_list()
RETURNS TABLE(
    graph_name  TEXT,
    graph_id    INTEGER,
    table_count BIGINT,
    node_count  BIGINT,
    edge_count  BIGINT
)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT
        m.graph_name,
        m.graph_id,
        COUNT(DISTINCT CASE WHEN m.mapping_type = 'node'
              THEN m.source_schema || '.' || m.source_table END) AS table_count,
        COALESCE((SELECT count(*) FROM pdb_nodes n WHERE n.graph_id = m.graph_id), 0) AS node_count,
        COALESCE((SELECT count(*) FROM pdb_edges_topology e WHERE e.graph_id = m.graph_id), 0) AS edge_count
    FROM pdb_mapped_graph_mappings m
    GROUP BY m.graph_name, m.graph_id
    ORDER BY m.graph_name;
END $$;

-- ============================================================================
-- pdb_mapped_graph_create_c / pdb_mapped_graph_add_relation_c
--
-- C-inline versions of the plpgsql create/add_relation functions. These
-- build and cache one prepared SPI plan per (graph, schema, table) so
-- repeated calls (refresh) execute the cached plan directly, for callers
-- that register or refresh many sources.
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_mapped_graph_create_c(
    p_graph_name TEXT,
    p_source     TEXT,
    p_id_columns TEXT[]
) RETURNS TABLE(graph_id INTEGER, nodes_synced BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mapped_graph_create_c'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_mapped_graph_add_relation_c(
    p_graph_name TEXT,
    p_source     TEXT,
    p_fk_columns TEXT[],
    p_target     TEXT,
    p_edge_type  TEXT
) RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mapped_graph_add_relation_c'
LANGUAGE C STRICT;
