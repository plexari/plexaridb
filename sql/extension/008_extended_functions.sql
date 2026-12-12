-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Extended functions — core capabilities that do not belong to an earlier file
-- ============================================================================
-- Nothing here is an enterprise feature, and a filename is not a license
-- fact: the statements here are core code on the Apache side of the
-- license boundary, not across it.
--
-- What is here, all Apache 2.0, all core:
--
--   index utilities (label, property, deferred/async)   multi-graph management
--   materialized graph views    multi-property full-text search (FTS)
--   UNION materialized views    dynamic embedding recompute
--   semantic path expansion     schema introspection
--   SQL/PGQ (SQL:2023 property graph queries) compatibility, PGQ→Cypher
--   translation and GRAPH_TABLE emulation
--   a semantic SQL layer for large language model (LLM) and
--   retrieval-augmented generation (RAG) clients    batch import + bulk load
--
-- The enterprise tier as VALUE.md defines it — RBAC, RLS, SIEM audit — lives
-- in enterprise/ under BSL 1.1.  None of it is here.  If you are reading this
-- file to decide whether a change crosses the license boundary, the answer is
-- no; scripts/check-license-boundary.sh is the check, not the filename.
--
-- The 008_ prefix is load-bearing: sql/extension/versions/plexaridb--0.1.0.sql is
-- built by lexical sort over sql/extension/[0-9]*.sql, and the index utilities
-- above are used by later-numbered files.  Renumbering reorders the install.
-- ============================================================================

-- ============================================================================
-- Label Index Utility
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_create_label_index(label_name TEXT)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- pdb_nodes is served by the graph store: no B-tree can be built over
    -- it.  A label lookup is served by pdb_nodes_labels from the store's
    -- label-keyed section, so a per-label index has nothing to add.
    RAISE EXCEPTION 'label indexes are not supported: pdb_nodes is served by the graph store'
        USING HINT = 'A label lookup is served by pdb_nodes_labels from the store''s label-keyed section already.',
              ERRCODE = 'feature_not_supported';
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_drop_label_index(label_name TEXT)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    EXECUTE format(
        'DROP INDEX IF EXISTS %I',
        'idx_pdb_nodes_label_' || lower(label_name)
    );
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_ensure_analyzed(threshold_seconds INTEGER DEFAULT 3600)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    nodes_stale BOOLEAN := false;
    edges_stale BOOLEAN := false;
    last_ts TIMESTAMP;
BEGIN
    SELECT GREATEST(last_analyze, last_autoanalyze) INTO last_ts
    FROM pg_stat_user_tables WHERE schemaname = 'plexaridb' AND relname = 'pdb_nodes';
    IF last_ts IS NULL OR
       EXTRACT(EPOCH FROM (now() - last_ts)) > threshold_seconds THEN
        nodes_stale := true;
        ANALYZE pdb_nodes;
    END IF;

    SELECT GREATEST(last_analyze, last_autoanalyze) INTO last_ts
    FROM pg_stat_user_tables WHERE schemaname = 'plexaridb' AND relname = 'pdb_edges_topology';
    IF last_ts IS NULL OR
       EXTRACT(EPOCH FROM (now() - last_ts)) > threshold_seconds THEN
        edges_stale := true;
        ANALYZE pdb_edges_topology;
        ANALYZE pdb_edge_payload;
    END IF;

    RETURN nodes_stale OR edges_stale;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Property Index Utilities
--
-- B-tree expression indexes on JSONB properties for ORDER BY acceleration
-- and selective WHERE filters on specific properties.
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_create_property_index(
    target TEXT,          -- 'nodes' or 'edges'
    property_name TEXT    -- JSONB property key
)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF target = 'nodes' THEN
        -- pdb_nodes is served by the graph store: no B-tree can be built
        -- over it; a node property a query filters or sorts on is
        -- registered as a typed column of its type instead, with its
        -- value-sorted pairs for the lookup.  This form cannot name the
        -- type.
        RAISE EXCEPTION 'node property indexes are not supported: pdb_nodes is served by the graph store'
            USING HINT = 'Register the property with pdb_store_register_node_index(node_type, key, kind): a typed column of the type and its value-sorted pairs, which pdb_store_node_lookup reads.',
                  ERRCODE = 'feature_not_supported';
    ELSIF target = 'edges' THEN
        -- The edge payload is served by the graph store: no index can be
        -- built over it; a frequently read edge property is registered as
        -- a hot property instead.
        RAISE EXCEPTION 'edge property indexes are not supported: the edge payload is served by the graph store'
            USING HINT = 'Register the property with pdb_store_register_hot_edge_property(prop_key, edge_type) to read it from the store''s hot columns.',
                  ERRCODE = 'feature_not_supported';
    ELSE
        RAISE EXCEPTION 'target must be ''nodes'' or ''edges'', got: %', target;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- The named form, refused like the form above.
CREATE OR REPLACE FUNCTION pdb_create_property_index(
    p_name TEXT,
    p_property TEXT,
    p_table TEXT DEFAULT 'pdb_nodes',
    p_settings JSONB DEFAULT '{}'::jsonb
)
RETURNS TEXT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Both tables are served by the graph store: no index is built over
    -- either, so every call refuses, naming the registration that serves
    -- the property instead.
    IF lower(p_table) = 'pdb_nodes' THEN
        RAISE EXCEPTION 'node property indexes are not supported: pdb_nodes is served by the graph store'
            USING HINT = 'Register the property with pdb_store_register_node_index(node_type, key, kind): a typed column of the type and its value-sorted pairs, which pdb_store_node_lookup reads.',
                  ERRCODE = 'feature_not_supported';
    ELSIF lower(p_table) = 'pdb_edges' THEN
        RAISE EXCEPTION 'edge property indexes are not supported: the edge payload is served by the graph store'
            USING HINT = 'Register the property with pdb_store_register_hot_edge_property(prop_key, edge_type) to read it from the store''s hot columns.',
                  ERRCODE = 'feature_not_supported';
    ELSE
        RAISE EXCEPTION 'Invalid table: % (must be pdb_nodes or pdb_edges)', p_table;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_create_property_index(TEXT, TEXT, TEXT, JSONB) IS
'Refused: pdb_nodes and the edge payload are served by the graph store, and no
index is built over either.  A node property a query filters or sorts on is
registered as a typed column of its type with
pdb_store_register_node_index(node_type, key, kind); a frequently read edge
property as a hot property with pdb_store_register_hot_edge_property(prop_key,
edge_type).  The error''s hint names the one for the table given; any other
table is an error.';

CREATE OR REPLACE FUNCTION pdb_drop_property_index(
    target TEXT,
    property_name TEXT
)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- pdb_create_property_index(target, property) refuses, so there is no
    -- index of this form to drop; the store's indexes are dropped by name.
    IF target NOT IN ('nodes', 'edges') OR target IS NULL THEN
        RAISE EXCEPTION 'target must be ''nodes'' or ''edges'', got: %', target;
    END IF;
    RAISE EXCEPTION 'no % property index exists to drop: none is built over the store-backed tables', target
        USING ERRCODE = 'feature_not_supported',
              HINT = CASE WHEN target = 'nodes'
                     THEN 'Drop a store node index by name with pdb_drop_property_index(index_name) or Cypher DROP INDEX; pdb_list_property_indexes() lists them.'
                     ELSE 'A hot edge property is not an index; pdb_list_property_indexes() lists them.' END;
END;
$$ LANGUAGE plpgsql;

-- Drop a store node index by its name through Cypher DROP INDEX, so the
-- checks are that statement's: an index a constraint owns is refused (drop
-- the constraint).  Only a name the store registers is passed on; any other
-- answers false, and no PostgreSQL index of that name is touched.
CREATE OR REPLACE FUNCTION _pdb_drop_store_node_index(p_name TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_store_node_indexes i WHERE i.index_name = p_name) THEN
        RETURN false;
    END IF;
    PERFORM pdb_cypher(format('DROP INDEX `%s`', replace(p_name, '`', '``')));
    RETURN true;
END;
$$;
REVOKE EXECUTE ON FUNCTION _pdb_drop_store_node_index(TEXT) FROM PUBLIC;

-- Drop a property index by name: a named store node index (Cypher CREATE
-- INDEX).  false when the store has no index of that name.
CREATE OR REPLACE FUNCTION pdb_drop_property_index(p_name TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN _pdb_drop_store_node_index(p_name);
END;
$$;

CREATE OR REPLACE FUNCTION pdb_suggest_property_indexes()
RETURNS TABLE(
    target TEXT,
    property_key TEXT,
    distinct_values BIGINT,
    selectivity NUMERIC,
    has_index BOOLEAN
) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    total_nodes BIGINT;
    total_edges BIGINT;
BEGIN
    SELECT count(*) INTO total_nodes FROM plexaridb._pdb_scope_nodes();
    SELECT count(*) INTO total_edges FROM plexaridb._pdb_scope_edges();

    -- Node properties
    IF total_nodes > 0 THEN
        RETURN QUERY
        SELECT
            'nodes'::TEXT AS target,
            k.key AS property_key,
            count(DISTINCT k.value)::BIGINT AS distinct_values,
            round(1.0 / NULLIF(count(DISTINCT k.value), 0), 4) AS selectivity,
            -- A node key is served when the store indexes it for some node
            -- type; no PostgreSQL index is built over pdb_nodes.
            EXISTS(
                SELECT 1 FROM pdb_store_node_indexes i WHERE i.prop_key = k.key
            ) AS has_index
        FROM plexaridb._pdb_scope_nodes(), jsonb_each_text(properties) AS k(key, value)
        GROUP BY k.key
        HAVING count(DISTINCT k.value) > 1
        ORDER BY count(DISTINCT k.value) DESC;
    END IF;

    -- Edge properties
    IF total_edges > 0 THEN
        RETURN QUERY
        SELECT
            'edges'::TEXT AS target,
            k.key AS property_key,
            count(DISTINCT k.value)::BIGINT AS distinct_values,
            round(1.0 / NULLIF(count(DISTINCT k.value), 0), 4) AS selectivity,
            -- An edge key is served when it is a hot property of some
            -- relationship type.
            EXISTS(
                SELECT 1 FROM pdb_store_hot_edge_properties h WHERE h.prop_key = k.key
            ) AS has_index
        FROM plexaridb._pdb_scope_edges() e, jsonb_each_text(e.properties) AS k(key, value)
        GROUP BY k.key
        HAVING count(DISTINCT k.value) > 1
        ORDER BY count(DISTINCT k.value) DESC;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Deferred / Async Index Support
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_create_property_index_async(
    p_name TEXT,
    p_property TEXT,
    p_table TEXT DEFAULT 'pdb_nodes',
    p_settings JSONB DEFAULT '{}'::jsonb
)
RETURNS TEXT
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Both tables are served by the graph store: no index is built over
    -- either, so every call refuses, naming the registration that serves
    -- the property instead.
    IF lower(p_table) = 'pdb_nodes' THEN
        RAISE EXCEPTION 'node property indexes are not supported: pdb_nodes is served by the graph store'
            USING HINT = 'Register the property with pdb_store_register_node_index(node_type, key, kind): a typed column of the type and its value-sorted pairs, which pdb_store_node_lookup reads.',
                  ERRCODE = 'feature_not_supported';
    ELSIF lower(p_table) = 'pdb_edges' THEN
        RAISE EXCEPTION 'edge property indexes are not supported: the edge payload is served by the graph store'
            USING HINT = 'Register the property with pdb_store_register_hot_edge_property(prop_key, edge_type) to read it from the store''s hot columns.',
                  ERRCODE = 'feature_not_supported';
    ELSE
        RAISE EXCEPTION 'Invalid table: % (must be pdb_nodes or pdb_edges)', p_table;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_create_property_index_async(TEXT, TEXT, TEXT, JSONB) IS
'Refused, like pdb_create_property_index: pdb_nodes and the edge payload are
served by the graph store, and no index is built over either, concurrently or
not.  A node property a query filters or sorts on is
registered as a typed column of its type with
pdb_store_register_node_index(node_type, key, kind); a frequently read edge
property as a hot property with pdb_store_register_hot_edge_property(prop_key,
edge_type).  The error''s hint names the one for the table given; any other
table is an error.';

CREATE OR REPLACE FUNCTION pdb_reindex_async(p_name TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- A store node index is no PostgreSQL index: its pairs are rebuilt with
    -- the store, so there is nothing to REINDEX.
    IF EXISTS (SELECT 1 FROM pdb_store_node_indexes i WHERE i.index_name = p_name) THEN
        RAISE EXCEPTION 'index % is a store index: it is rebuilt with the graph store, not reindexed', p_name
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'The janitor rebuilds the store after a write; pdb_graph_store_build() rebuilds it now.';
    END IF;
    RAISE EXCEPTION 'Index not found: %', p_name
        USING ERRCODE = 'undefined_object',
              HINT = 'pdb_list_property_indexes() lists the property indexes.';
END;
$$;

COMMENT ON FUNCTION pdb_reindex_async(TEXT) IS
'Refused: the property indexes are the graph store''s node indexes, which
are no PostgreSQL indexes and are rebuilt with the store (by the janitor
after a write, or pdb_graph_store_build()), so there is nothing to
REINDEX.  A name that is no store index is an error too.';

CREATE OR REPLACE FUNCTION pdb_index_maintenance_config(
    p_name TEXT DEFAULT NULL,
    p_fastupdate BOOLEAN DEFAULT NULL,
    p_gin_pending_list_limit INT DEFAULT NULL
)
RETURNS TABLE(
    index_name TEXT,
    pg_index_name TEXT,
    fastupdate TEXT,
    gin_pending_list_limit TEXT,
    valid BOOLEAN,
    size TEXT
)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_idx RECORD;
    v_alter TEXT;
BEGIN
    IF p_name IS NOT NULL AND (p_fastupdate IS NOT NULL OR p_gin_pending_list_limit IS NOT NULL) THEN
        SELECT r.index_name AS pg_index_name INTO v_idx
        FROM pdb_node_fulltext_indexes r WHERE r.index_name = p_name;
        IF v_idx IS NULL THEN
            RAISE EXCEPTION 'Index not found: %', p_name
                USING HINT = 'The GIN indexes the extension builds are the full-text node indexes (pdb_fulltext_create_index); the store''s property indexes have no pending list.';
        END IF;
        IF p_fastupdate IS NOT NULL THEN
            v_alter := format('ALTER INDEX %I SET (fastupdate = %s)',
                              v_idx.pg_index_name, p_fastupdate::text);
            EXECUTE v_alter;
        END IF;
        IF p_gin_pending_list_limit IS NOT NULL THEN
            v_alter := format('ALTER INDEX %I SET (gin_pending_list_limit = %s)',
                              v_idx.pg_index_name, p_gin_pending_list_limit);
            EXECUTE v_alter;
        END IF;
    END IF;
    RETURN QUERY
    SELECT
        pi.index_name,
        pi.pg_index_name,
        COALESCE(
            (SELECT option_value FROM pg_options_to_table(
                (SELECT reloptions FROM pg_class WHERE oid = to_regclass(format('plexaridb.%I', pi.pg_index_name))))
             WHERE option_name = 'fastupdate'),
            'on'
        ) AS fastupdate,
        COALESCE(
            (SELECT option_value FROM pg_options_to_table(
                (SELECT reloptions FROM pg_class WHERE oid = to_regclass(format('plexaridb.%I', pi.pg_index_name))))
             WHERE option_name = 'gin_pending_list_limit'),
            current_setting('gin_pending_list_limit')
        ) AS gin_pending_list_limit,
        COALESCE(
            (SELECT i.indisvalid FROM pg_index i
             JOIN pg_class c ON c.oid = i.indexrelid
             WHERE c.oid = to_regclass(format('plexaridb.%I', pi.pg_index_name))),
            false
        ) AS valid,
        COALESCE(
            pg_size_pretty(pg_relation_size(to_regclass(format('plexaridb.%I', pi.pg_index_name)))),
            '0 bytes'
        ) AS size
    FROM (SELECT r.index_name, r.index_name AS pg_index_name
            FROM pdb_node_fulltext_indexes r) pi
    WHERE p_name IS NULL OR pi.index_name = p_name
    ORDER BY pi.index_name;
END;
$$;

COMMENT ON FUNCTION pdb_index_maintenance_config(TEXT, BOOLEAN, INT) IS
'View and configure GIN index fast-update settings for deferred index maintenance.

The GIN indexes the extension builds are the full-text node indexes
(pdb_fulltext_create_index), one per registered name; those are the indexes
listed and configured here.  The store''s property indexes are not
PostgreSQL indexes and have no pending list.

GIN indexes support a "fast update" mode where new entries are accumulated in a
pending list and batch-flushed during VACUUM. This trades read speed for write speed.

Parameters:
  p_name:                   Index name (NULL = show all GIN indexes)
  p_fastupdate:             Enable/disable fast-update (NULL = no change)
  p_gin_pending_list_limit: Pending list size in KB before auto-flush (NULL = no change)

Returns: Current settings, validity, and size for matching GIN indexes.

Examples:
  -- View all GIN index settings
  SELECT * FROM pdb_index_maintenance_config();

  -- Enable deferred writes on a GIN index
  SELECT * FROM pdb_index_maintenance_config(''ft_bio'', true, 1024);

  -- Disable deferred writes (immediate consistency)
  SELECT * FROM pdb_index_maintenance_config(''ft_bio'', false);
';

-- ============================================================================
-- Multi-Graph Management Functions
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_create_graph(graph_name TEXT)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_create_graph'
LANGUAGE C STRICT VOLATILE;

CREATE OR REPLACE FUNCTION pdb_drop_graph(graph_name TEXT)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_drop_graph'
LANGUAGE C STRICT VOLATILE;

-- The two-argument form, for callers that pass a cascade flag.  A drop
-- always removes the graph's nodes, relationships and memberships with
-- its catalog row, so the flag changes nothing; the form exists so that
-- pdb_drop_graph('x', true) is not an unknown function, and it answers
-- false, without an error, for a graph that does not exist.
CREATE OR REPLACE FUNCTION pdb_drop_graph(graph_name TEXT, cascade BOOLEAN)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_drop_graph(graph_name);
    RETURN true;
EXCEPTION WHEN undefined_object THEN
    -- Idempotent: 2-arg form treats missing graph as no-op (matches the
    -- "informational only" intent of the cascade flag).  Callers that
    -- want strict semantics use the 1-arg form.
    RETURN false;
END;
$$ LANGUAGE plpgsql VOLATILE;

COMMENT ON FUNCTION pdb_drop_graph(TEXT, BOOLEAN) IS
    'Drop a named graph as pdb_drop_graph(graph_name) does: its nodes, '
    'relationships and memberships go with its catalog row.  The cascade flag '
    'changes nothing.  Returns true, or false (no error) when the graph does '
    'not exist.';

CREATE OR REPLACE FUNCTION pdb_list_graphs()
RETURNS TABLE(graph_id INTEGER, graph_name TEXT, created_at TIMESTAMP)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_list_graphs'
LANGUAGE C STABLE;

-- ============================================================================
-- Materialized Graph Views
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_materialized_views (
    view_id SERIAL PRIMARY KEY,
    view_name TEXT UNIQUE NOT NULL,
    cypher_query TEXT NOT NULL,
    graph_id INTEGER DEFAULT 1,
    created_at TIMESTAMP DEFAULT NOW(),
    refreshed_at TIMESTAMP
);

CREATE OR REPLACE FUNCTION pdb_create_materialized_view(
    view_name TEXT,
    cypher_query TEXT
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_create_materialized_view'
LANGUAGE C STRICT VOLATILE;

CREATE OR REPLACE FUNCTION pdb_refresh_materialized_view(
    view_name TEXT
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_refresh_materialized_view'
LANGUAGE C STRICT VOLATILE;

CREATE OR REPLACE FUNCTION pdb_drop_materialized_view(
    view_name TEXT
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_drop_materialized_view'
LANGUAGE C STRICT VOLATILE;

-- ============================================================================
-- Full-Text Search Functions (Multi-Property)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_fulltext_create_index(
    target TEXT, index_name TEXT, property_names TEXT[])
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_name CONSTANT TEXT   := index_name;
    v_keys CONSTANT TEXT[] := property_names;
BEGIN
    IF target = 'edges' THEN
        -- The edge payload is served by the graph store: no index can be
        -- built over it.  pdb_fulltext_search_edges still searches edge
        -- properties, unindexed.
        RAISE EXCEPTION 'edge full-text indexes are not supported: the edge payload is served by the graph store'
            USING HINT = 'pdb_fulltext_search_edges searches edge properties without an index.',
                  ERRCODE = 'feature_not_supported';
    ELSIF target IS DISTINCT FROM 'nodes' THEN
        RAISE EXCEPTION 'target must be ''nodes'' or ''edges'', got: %', target;
    END IF;
    IF array_length(v_keys, 1) IS NULL OR array_length(v_keys, 1) < 1 THEN
        RAISE EXCEPTION 'property_names must contain at least one property';
    END IF;
    -- A node index is a registry row, its documents, and a GIN over them on
    -- pdb_node_fulltext under the caller's name; pdb_nodes cannot host an
    -- index build once the graph store serves it (001_schema.sql).  A
    -- registered name is left as it is, as CREATE INDEX IF NOT EXISTS leaves
    -- an existing index.
    IF EXISTS (SELECT 1 FROM pdb_node_fulltext_indexes r WHERE r.index_name = v_name) THEN
        RAISE NOTICE 'full-text index "%" already exists, skipping', v_name;
        RETURN;
    END IF;
    INSERT INTO pdb_node_fulltext_indexes (index_name, config, property_names)
    VALUES (v_name, 'pg_catalog.english', v_keys);
    INSERT INTO pdb_node_fulltext (nid, index_name, document)
    SELECT n.node_id, v_name, _pdb_fulltext_document(n.properties, v_keys, 'english')
      FROM pdb_nodes n;
    EXECUTE format('CREATE INDEX %I ON pdb_node_fulltext USING gin (document) WHERE index_name = %L',
                   v_name, v_name);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_fulltext_drop_index(index_name TEXT)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_name CONSTANT TEXT := index_name;
BEGIN
    -- A registered node index takes its documents with it (the registry's
    -- foreign key cascades) and its GIN; any other name is dropped as an
    -- index.
    DELETE FROM pdb_node_fulltext_indexes r WHERE r.index_name = v_name;
    EXECUTE format('DROP INDEX IF EXISTS %I', v_name);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_fulltext_search_nodes(
    property_names TEXT[], query_text TEXT, search_config TEXT DEFAULT 'english')
RETURNS TABLE(node_id BIGINT, node_type TEXT, properties JSONB, rank REAL) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_keys CONSTANT TEXT[] := property_names;
    prop TEXT; parts TEXT[] := '{}'; tsvec_expr TEXT; idx TEXT;
BEGIN
    IF array_length(v_keys, 1) IS NULL OR array_length(v_keys, 1) < 1 THEN
        RAISE EXCEPTION 'property_names must contain at least one property';
    END IF;
    -- A registered index over the same keys, in the same order and under the
    -- same configuration, holds exactly the document the expression below
    -- computes, so its documents answer with the same rows and ranks.  They
    -- are read joined through pdb_nodes, so row security applies.
    SELECT r.index_name INTO idx
      FROM pdb_node_fulltext_indexes r
     WHERE r.property_names = v_keys
       AND r.config::regconfig = search_config::regconfig
     ORDER BY r.index_name
     LIMIT 1;
    IF idx IS NOT NULL THEN
        RETURN QUERY EXECUTE format(
            'SELECT n.node_id, n.node_type, n.properties,
                    ts_rank(ft.document, plainto_tsquery(%L, %L)) AS rank
             FROM pdb_node_fulltext ft
             JOIN pdb_nodes n ON n.node_id = ft.nid
             WHERE ft.index_name = %L
               AND ft.document @@ plainto_tsquery(%L, %L)
             ORDER BY rank DESC',
            search_config, query_text, idx, search_config, query_text);
        RETURN;
    END IF;
    FOREACH prop IN ARRAY v_keys LOOP
        parts := array_append(parts, format('coalesce(n.properties->>%L, '''')', prop));
    END LOOP;
    tsvec_expr := format('to_tsvector(%L, ', search_config) || array_to_string(parts, ' || '' '' || ') || ')';
    RETURN QUERY EXECUTE format(
        'SELECT n.node_id, n.node_type, n.properties,
                ts_rank(%s, plainto_tsquery(%L, %L)) AS rank
         FROM pdb_nodes n WHERE %s @@ plainto_tsquery(%L, %L) ORDER BY rank DESC',
        tsvec_expr, search_config, query_text, tsvec_expr, search_config, query_text);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_fulltext_search_edges(
    property_names TEXT[], query_text TEXT, search_config TEXT DEFAULT 'english')
RETURNS TABLE(edge_id BIGINT, from_node BIGINT, to_node BIGINT, edge_type TEXT, properties JSONB, rank REAL) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    prop TEXT; parts TEXT[] := '{}'; tsvec_expr TEXT;
BEGIN
    IF array_length(property_names, 1) IS NULL OR array_length(property_names, 1) < 1 THEN
        RAISE EXCEPTION 'property_names must contain at least one property';
    END IF;
    FOREACH prop IN ARRAY property_names LOOP
        parts := array_append(parts, format('coalesce(e.properties->>%L, '''')', prop));
    END LOOP;
    tsvec_expr := format('to_tsvector(%L, ', search_config) || array_to_string(parts, ' || '' '' || ') || ')';
    -- Unindexed: the payload is served by the graph store, which cannot host
    -- an index build.  The current graph's relationships are read through
    -- the scope helper.
    RETURN QUERY EXECUTE format(
        'SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, e.properties,
                ts_rank(%s, plainto_tsquery(%L, %L)) AS rank
         FROM plexaridb._pdb_scope_edges() e
         WHERE %s @@ plainto_tsquery(%L, %L) ORDER BY rank DESC',
        tsvec_expr, search_config, query_text, tsvec_expr, search_config, query_text);
END;
$$ LANGUAGE plpgsql;

-- Full-text search on node properties
CREATE OR REPLACE FUNCTION pdb_fulltext_search_nodes(
    p_query TEXT,
    p_property TEXT DEFAULT NULL,
    p_config TEXT DEFAULT 'english',
    p_limit INT DEFAULT 100
)
RETURNS TABLE(node_id BIGINT, node_type TEXT, node_labels TEXT[],
              properties JSONB, rank REAL, headline TEXT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    tsq tsquery;
BEGIN
    -- Parse query: support phrase ("exact phrase"), prefix (word:*), and boolean (& | !)
    BEGIN
        tsq := websearch_to_tsquery(p_config::regconfig, p_query);
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        tsq := plainto_tsquery(p_config::regconfig, p_query);
    END;

    IF p_property IS NOT NULL THEN
        RETURN QUERY
        SELECT n.node_id, n.node_type, n.node_labels, n.properties,
               ts_rank(to_tsvector(p_config::regconfig, COALESCE(n.properties ->> p_property, '')), tsq) AS rank,
               ts_headline(p_config::regconfig, COALESCE(n.properties ->> p_property, ''),
                           tsq, 'StartSel=**, StopSel=**') AS headline
        FROM pdb_nodes n
        WHERE to_tsvector(p_config::regconfig, COALESCE(n.properties ->> p_property, '')) @@ tsq
        ORDER BY rank DESC
        LIMIT p_limit;
    ELSE
        -- Search across all text properties
        RETURN QUERY
        SELECT n.node_id, n.node_type, n.node_labels, n.properties,
               ts_rank(to_tsvector(p_config::regconfig, COALESCE(n.properties::text, '')), tsq) AS rank,
               ts_headline(p_config::regconfig, COALESCE(n.properties::text, ''),
                           tsq, 'StartSel=**, StopSel=**') AS headline
        FROM pdb_nodes n
        WHERE to_tsvector(p_config::regconfig, COALESCE(n.properties::text, '')) @@ tsq
        ORDER BY rank DESC
        LIMIT p_limit;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_fulltext_search_nodes(TEXT, TEXT, TEXT, INT) IS
'Full-text search on node properties with phrase, wildcard, and boolean support.

Uses PostgreSQL tsvector/tsquery for ranked full-text search.
Supports web-search syntax: phrases in quotes, prefix with *, boolean OR.

Parameters:
  p_query:    Search query (supports phrases, wildcards, boolean)
  p_property: Property key to search (NULL = search all properties)
  p_config:   Text search config (default: english)
  p_limit:    Max results (default: 100)

Examples:
  SELECT * FROM pdb_fulltext_search_nodes(''machine learning'', ''bio'');
  SELECT * FROM pdb_fulltext_search_nodes(''"exact phrase"'', ''title'');
  SELECT * FROM pdb_fulltext_search_nodes(''graph OR network'', NULL, ''english'', 10);
';

-- Full-text search on edge properties
CREATE OR REPLACE FUNCTION pdb_fulltext_search_edges(
    p_query TEXT,
    p_property TEXT DEFAULT NULL,
    p_config TEXT DEFAULT 'english',
    p_limit INT DEFAULT 100
)
RETURNS TABLE(edge_id BIGINT, from_node BIGINT, to_node BIGINT,
              edge_type TEXT, properties JSONB, rank REAL, headline TEXT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    tsq tsquery;
BEGIN
    BEGIN
        tsq := websearch_to_tsquery(p_config::regconfig, p_query);
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        tsq := plainto_tsquery(p_config::regconfig, p_query);
    END;

    IF p_property IS NOT NULL THEN
        RETURN QUERY
        SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, e.properties,
               ts_rank(to_tsvector(p_config::regconfig, COALESCE(e.properties ->> p_property, '')), tsq) AS rank,
               ts_headline(p_config::regconfig, COALESCE(e.properties ->> p_property, ''),
                           tsq, 'StartSel=**, StopSel=**') AS headline
        FROM plexaridb._pdb_scope_edges() e
        WHERE to_tsvector(p_config::regconfig, COALESCE(e.properties ->> p_property, '')) @@ tsq
        ORDER BY rank DESC
        LIMIT p_limit;
    ELSE
        RETURN QUERY
        SELECT e.edge_id, e.from_node, e.to_node, e.edge_type, e.properties,
               ts_rank(to_tsvector(p_config::regconfig, COALESCE(e.properties::text, '')), tsq) AS rank,
               ts_headline(p_config::regconfig, COALESCE(e.properties::text, ''),
                           tsq, 'StartSel=**, StopSel=**') AS headline
        FROM plexaridb._pdb_scope_edges() e
        WHERE to_tsvector(p_config::regconfig, COALESCE(e.properties::text, '')) @@ tsq
        ORDER BY rank DESC
        LIMIT p_limit;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_fulltext_search_edges(TEXT, TEXT, TEXT, INT) IS
'Full-text search on edge properties with phrase, wildcard, and boolean support.

Examples:
  SELECT * FROM pdb_fulltext_search_edges(''important'', ''description'');
';

-- Every full-text index of the database.  A node index made by
-- pdb_fulltext_create_index is its registry row (pdb_node_fulltext_indexes)
-- and a GIN over pdb_node_fulltext whose definition names no tsvector, so
-- it is read from the registry; every other one, pdb_create_text_index's
-- included, is an index whose definition computes or holds a tsvector.
-- pdb_list_fulltext_indexes answers the same rows.
CREATE OR REPLACE FUNCTION pdb_fulltext_list_indexes()
RETURNS TABLE(index_name TEXT, table_name TEXT, index_definition TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT u.index_name, u.table_name, u.index_definition
    FROM (
        SELECT r.index_name::TEXT, 'pdb_node_fulltext'::TEXT AS table_name,
               i.indexdef::TEXT AS index_definition
        FROM pdb_node_fulltext_indexes r
        LEFT JOIN pg_indexes i
          ON i.schemaname = 'plexaridb' AND i.tablename = 'pdb_node_fulltext'
         AND i.indexname = r.index_name
        UNION ALL
        SELECT i.indexname::TEXT, i.tablename::TEXT, i.indexdef::TEXT
        FROM pg_indexes i
        WHERE i.indexdef ILIKE '%tsvector%'
          AND NOT (i.schemaname = 'plexaridb' AND i.tablename = 'pdb_node_fulltext')
    ) u
    ORDER BY u.table_name, u.index_name;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- Multi-Source (UNION) Materialized Views
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_create_union_view(view_name TEXT, cypher_queries TEXT[])
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    union_sql TEXT := ''; q TEXT; i INT := 0; backing_table TEXT;
BEGIN
    IF array_length(cypher_queries, 1) IS NULL OR array_length(cypher_queries, 1) < 1 THEN
        RAISE EXCEPTION 'cypher_queries must contain at least one query';
    END IF;
    IF view_name ~ '[^a-zA-Z0-9_]' THEN
        RAISE EXCEPTION 'view_name must contain only alphanumeric characters and underscores';
    END IF;
    backing_table := 'pdb_matview_' || view_name;
    FOREACH q IN ARRAY cypher_queries LOOP
        IF i > 0 THEN union_sql := union_sql || ' UNION ALL '; END IF;
        union_sql := union_sql || format('SELECT * FROM pdb_cypher(%L)', q);
        i := i + 1;
    END LOOP;
    INSERT INTO pdb_materialized_views (view_name, cypher_query, graph_id)
    VALUES (view_name, array_to_string(cypher_queries, E'\n---UNION---\n'), 1);
    EXECUTE format('CREATE TABLE %I AS %s', backing_table, union_sql);
    UPDATE pdb_materialized_views SET refreshed_at = NOW()
    WHERE pdb_materialized_views.view_name = $1;
EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'materialized view ''%'' already exists', view_name;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_refresh_union_view(view_name TEXT)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    stored_query TEXT; parts TEXT[]; union_sql TEXT := ''; q TEXT; i INT := 0; backing_table TEXT;
BEGIN
    IF view_name ~ '[^a-zA-Z0-9_]' THEN
        RAISE EXCEPTION 'view_name must contain only alphanumeric characters and underscores';
    END IF;
    backing_table := 'pdb_matview_' || view_name;
    SELECT cypher_query INTO stored_query FROM pdb_materialized_views mv
    WHERE mv.view_name = $1;
    IF stored_query IS NULL THEN
        RAISE EXCEPTION 'materialized view ''%'' does not exist', view_name;
    END IF;
    IF stored_query LIKE E'%\n---UNION---\n%' THEN
        parts := string_to_array(stored_query, E'\n---UNION---\n');
    ELSE parts := ARRAY[stored_query];
    END IF;
    FOREACH q IN ARRAY parts LOOP
        IF i > 0 THEN union_sql := union_sql || ' UNION ALL '; END IF;
        union_sql := union_sql || format('SELECT * FROM pdb_cypher(%L)', q);
        i := i + 1;
    END LOOP;
    EXECUTE format('TRUNCATE %I', backing_table);
    EXECUTE format('INSERT INTO %I %s', backing_table, union_sql);
    UPDATE pdb_materialized_views SET refreshed_at = NOW()
    WHERE pdb_materialized_views.view_name = $1;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_query_view(view_name TEXT)
RETURNS SETOF RECORD 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF view_name ~ '[^a-zA-Z0-9_]' THEN
        RAISE EXCEPTION 'view_name must contain only alphanumeric characters and underscores';
    END IF;
    RETURN QUERY EXECUTE format('SELECT * FROM %I', 'pdb_matview_' || view_name);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_list_materialized_views()
RETURNS TABLE(view_name TEXT, query_count INT, created_at TIMESTAMP, refreshed_at TIMESTAMP, row_count BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT mv.view_name,
        CASE WHEN mv.cypher_query LIKE E'%\n---UNION---\n%'
             THEN array_length(string_to_array(mv.cypher_query, E'\n---UNION---\n'), 1) ELSE 1 END,
        mv.created_at, mv.refreshed_at,
        (SELECT reltuples::BIGINT FROM pg_class WHERE relname = 'pdb_matview_' || mv.view_name
            AND relnamespace = 'plexaridb'::regnamespace)
    FROM pdb_materialized_views mv ORDER BY mv.view_name;
END;
$$ LANGUAGE plpgsql;
-- ============================================================================
-- Dynamic Embedding Recomputation
-- Auto-recompute vector embeddings when nodes/edges change.
-- ============================================================================

-- Configuration table for auto-embedding pipeline
CREATE TABLE IF NOT EXISTS pdb_embedding_config (
    config_id SERIAL PRIMARY KEY,
    algorithm TEXT NOT NULL DEFAULT 'structural',
    dimensions INTEGER NOT NULL DEFAULT 4,
    params JSONB DEFAULT '{}',
    enabled BOOLEAN DEFAULT true,
    created_at TIMESTAMP DEFAULT NOW(),
    last_refresh TIMESTAMP
);

-- Compute structural embedding for a single node from edge topology.
-- Returns REAL[4]: [in_degree, out_degree, total_degree, neighbor_count]
CREATE OR REPLACE FUNCTION pdb_compute_node_structural(
    p_node_id BIGINT,
    p_graph_id INTEGER DEFAULT 1
) RETURNS REAL[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    in_deg REAL := 0;
    out_deg REAL := 0;
    total_deg REAL := 0;
    neighbor_cnt REAL := 0;
BEGIN
    SELECT
        COALESCE(SUM(CASE WHEN to_node = p_node_id THEN 1 ELSE 0 END), 0)::real,
        COALESCE(SUM(CASE WHEN from_node = p_node_id THEN 1 ELSE 0 END), 0)::real,
        COUNT(*)::real,
        COUNT(DISTINCT CASE WHEN from_node = p_node_id THEN to_node ELSE from_node END)::real
    INTO in_deg, out_deg, total_deg, neighbor_cnt
    FROM plexaridb._pdb_scope_topology(p_graph_id)
    WHERE (from_node = p_node_id OR to_node = p_node_id);

    RETURN ARRAY[in_deg, out_deg, total_deg, neighbor_cnt];
END;
$$ LANGUAGE plpgsql STABLE;

-- AFTER INSERT trigger on pdb_nodes: write the initial embedding for new nodes
CREATE OR REPLACE FUNCTION pdb_embedding_node_trigger()
RETURNS trigger
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cfg RECORD;
BEGIN
    -- Skip nested calls (a node inserted from inside another trigger)
    IF pg_trigger_depth() > 1 THEN
        RETURN NULL;
    END IF;

    SELECT * INTO cfg FROM pdb_embedding_config WHERE enabled = true LIMIT 1;
    IF FOUND AND cfg.algorithm = 'structural' THEN
        -- DO NOTHING: an embedding already stored for the node was written
        -- deliberately and wins over the computed one.
        INSERT INTO pdb_node_embeddings (nid, embedding)
        VALUES (NEW.node_id, pdb_compute_node_structural(NEW.node_id, NEW.graph_id))
        ON CONFLICT (nid) DO NOTHING;
    END IF;

    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- AFTER INSERT/UPDATE/DELETE trigger on pdb_edges: recompute affected nodes
CREATE OR REPLACE FUNCTION pdb_embedding_edge_trigger()
RETURNS trigger
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cfg RECORD;
    emb REAL[];
BEGIN
    SELECT * INTO cfg FROM pdb_embedding_config WHERE enabled = true LIMIT 1;
    IF NOT FOUND THEN
        IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
        RETURN NEW;
    END IF;

    -- An endpoint can be gone by the time this fires (removed in the same
    -- statement as the edge), and pdb_node_embeddings' foreign key would
    -- refuse its row, so each write first checks that the node exists.
    IF cfg.algorithm = 'structural' THEN
        IF TG_OP = 'DELETE' THEN
            emb := pdb_compute_node_structural(OLD.from_node, OLD.graph_id);
            INSERT INTO pdb_node_embeddings (nid, embedding)
            SELECT OLD.from_node, emb
            WHERE EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = OLD.from_node)
            ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

            emb := pdb_compute_node_structural(OLD.to_node, OLD.graph_id);
            INSERT INTO pdb_node_embeddings (nid, embedding)
            SELECT OLD.to_node, emb
            WHERE EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = OLD.to_node)
            ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

            RETURN OLD;
        ELSE
            emb := pdb_compute_node_structural(NEW.from_node, NEW.graph_id);
            INSERT INTO pdb_node_embeddings (nid, embedding)
            SELECT NEW.from_node, emb
            WHERE EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = NEW.from_node)
            ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

            emb := pdb_compute_node_structural(NEW.to_node, NEW.graph_id);
            INSERT INTO pdb_node_embeddings (nid, embedding)
            SELECT NEW.to_node, emb
            WHERE EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = NEW.to_node)
            ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

            RETURN NEW;
        END IF;
    END IF;

    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Enable auto-embedding: creates triggers and stores configuration.
-- algorithm: 'structural' (fast, per-node), 'node_embedding' (batch only), 'node2vec' (batch only)
CREATE OR REPLACE FUNCTION pdb_auto_embed_setup(
    p_algorithm TEXT DEFAULT 'structural',
    p_dimensions INTEGER DEFAULT 4
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    algo TEXT;
BEGIN
    algo := lower(p_algorithm);
    IF algo NOT IN ('structural', 'node_embedding', 'node2vec') THEN
        RAISE EXCEPTION 'Unknown algorithm: %. Use structural, node_embedding, or node2vec.', p_algorithm;
    END IF;

    -- Replace existing config
    DELETE FROM pdb_embedding_config;
    INSERT INTO pdb_embedding_config (algorithm, dimensions, enabled)
    VALUES (algo, p_dimensions, true);

    -- Create node trigger (AFTER INSERT: the embedding row it writes
    -- references the new node)
    IF EXISTS(SELECT 1 FROM pg_trigger WHERE tgname = 'trg_pdb_auto_embed_node'
              AND tgrelid = 'pdb_nodes'::regclass) THEN
        DROP TRIGGER trg_pdb_auto_embed_node ON pdb_nodes;
    END IF;
    CREATE TRIGGER trg_pdb_auto_embed_node
        AFTER INSERT ON pdb_nodes
        FOR EACH ROW
        EXECUTE FUNCTION pdb_embedding_node_trigger();

    -- Create edge trigger (AFTER for updating neighbor nodes)
    IF EXISTS(SELECT 1 FROM pg_trigger WHERE tgname = 'trg_pdb_auto_embed_edge'
              AND tgrelid = 'pdb_edges_topology'::regclass) THEN
        DROP TRIGGER trg_pdb_auto_embed_edge ON pdb_edges_topology;
    END IF;
    CREATE TRIGGER trg_pdb_auto_embed_edge
        AFTER INSERT OR UPDATE OR DELETE ON pdb_edges_topology
        FOR EACH ROW
        EXECUTE FUNCTION pdb_embedding_edge_trigger();

    RETURN format('Auto-embedding enabled: algorithm=%s, dimensions=%s', algo, p_dimensions);
END;
$$ LANGUAGE plpgsql;

-- Batch refresh all embeddings using full-graph C algorithms.
-- More accurate than per-node trigger computation (includes clustering, triangles).
CREATE OR REPLACE FUNCTION pdb_refresh_embeddings(
    p_algorithm TEXT DEFAULT NULL
) RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    algo TEXT;
    updated_count INTEGER := 0;
BEGIN
    IF p_algorithm IS NULL THEN
        SELECT algorithm INTO algo FROM pdb_embedding_config WHERE enabled = true LIMIT 1;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'No auto-embed config found. Call pdb_auto_embed_setup() first.';
        END IF;
    ELSE
        algo := lower(p_algorithm);
    END IF;

    -- Joined through pdb_nodes, so an id the producer returns for a node
    -- the table does not hold is skipped rather than refused by the
    -- foreign key.  The row count is the embeddings written.
    IF algo = 'structural' THEN
        INSERT INTO pdb_node_embeddings (nid, embedding)
        SELECT n.node_id,
               ARRAY[se.degree::real, se.clustering::real,
                     se.avg_neighbor_degree::real, se.triangle_count::real]
        FROM pdb_structural_embedding() se
        JOIN pdb_nodes n ON n.node_id = se.node_id
        ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
        GET DIAGNOSTICS updated_count = ROW_COUNT;

    ELSIF algo IN ('node_embedding', 'node2vec') THEN
        INSERT INTO pdb_node_embeddings (nid, embedding)
        SELECT n.node_id,
               ARRAY[ne.dim1::real, ne.dim2::real,
                     ne.dim3::real, ne.dim4::real]
        FROM pdb_node_embedding() ne
        JOIN pdb_nodes n ON n.node_id = ne.node_id
        ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
        GET DIAGNOSTICS updated_count = ROW_COUNT;

    ELSE
        RAISE EXCEPTION 'Unknown algorithm: %', algo;
    END IF;

    UPDATE pdb_embedding_config SET last_refresh = NOW() WHERE enabled = true;
    RETURN updated_count;
END;
$$ LANGUAGE plpgsql;

-- Show embedding pipeline status: total, embedded, stale node counts.
CREATE OR REPLACE FUNCTION pdb_embedding_status()
RETURNS TABLE(
    algorithm TEXT,
    dimensions INTEGER,
    enabled BOOLEAN,
    last_refresh TIMESTAMP,
    total_nodes BIGINT,
    embedded_nodes BIGINT,
    unembedded_nodes BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- Both embedding counts go through pdb_nodes, so embedded + unembedded
    -- = total over the rows the caller can see.
    RETURN QUERY
    SELECT
        cfg.algorithm,
        cfg.dimensions,
        cfg.enabled,
        cfg.last_refresh,
        (SELECT COUNT(*) FROM pdb_nodes)::bigint,
        (SELECT COUNT(*) FROM pdb_node_embeddings e
           JOIN pdb_nodes n ON n.node_id = e.nid)::bigint,
        (SELECT COUNT(*) FROM pdb_nodes n
          WHERE NOT EXISTS (SELECT 1 FROM pdb_node_embeddings e
                             WHERE e.nid = n.node_id))::bigint
    FROM pdb_embedding_config cfg
    WHERE cfg.enabled = true;
END;
$$ LANGUAGE plpgsql;

-- Disable auto-embedding: drops triggers and disables config.
CREATE OR REPLACE FUNCTION pdb_auto_embed_teardown()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF EXISTS(SELECT 1 FROM pg_trigger WHERE tgname = 'trg_pdb_auto_embed_node'
              AND tgrelid = 'pdb_nodes'::regclass) THEN
        DROP TRIGGER trg_pdb_auto_embed_node ON pdb_nodes;
    END IF;

    IF EXISTS(SELECT 1 FROM pg_trigger WHERE tgname = 'trg_pdb_auto_embed_edge'
              AND tgrelid = 'pdb_edges_topology'::regclass) THEN
        DROP TRIGGER trg_pdb_auto_embed_edge ON pdb_edges_topology;
    END IF;

    UPDATE pdb_embedding_config SET enabled = false;

    RETURN 'Auto-embedding disabled. Triggers removed.';
END;
$$ LANGUAGE plpgsql;
-- ============================================================================
-- Semantic Path Expansion
--
-- BFS traversal that scores neighbors by vector similarity to a query embedding.
-- Rather than decay a seed's score with distance, it computes the actual
-- cosine similarity at each hop, so the traversal follows meaning.
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_semantic_expand(
    query_vector REAL[],
    start_node BIGINT DEFAULT NULL,
    max_depth INTEGER DEFAULT 2,
    similarity_threshold DOUBLE PRECISION DEFAULT 0.3,
    top_k INTEGER DEFAULT 50
) RETURNS TABLE(
    node_id BIGINT,
    similarity DOUBLE PRECISION,
    depth INTEGER,
    path TEXT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_semantic_expand'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_semantic_expand(REAL[], BIGINT, INTEGER, DOUBLE PRECISION, INTEGER) IS
'Semantic path expansion: BFS traversal that scores each neighbor by vector
similarity to the query embedding. Filters out nodes below the similarity
threshold, returning only semantically relevant subgraphs.

Each neighbor is scored by its cosine similarity to the query embedding, so
the expansion keeps what is close in meaning rather than what is close in
hops, with no per-node model call.

Args:
  query_vector          - Query embedding vector (REAL[])
  start_node            - Starting node ID (NULL = use KNN seeds)
  max_depth             - Maximum BFS hops (1-5, default 2)
  similarity_threshold  - Minimum similarity to include (0.0-1.0, default 0.3)
  top_k                 - Maximum results (default 50)

Returns: TABLE(node_id, similarity, depth, path)

Examples:
  -- Expand from a specific node
  SELECT * FROM pdb_semantic_expand(
    ARRAY[0.1, 0.2, 0.3]::real[], 42, 2, 0.5, 20
  );

  -- Auto-seed from KNN search
  SELECT * FROM pdb_semantic_expand(
    ARRAY[0.1, 0.2, 0.3]::real[], NULL, 3, 0.3, 50
  );
';
-- ============================================================================
-- Schema Introspection Functions
--
-- The graph's labels, edge types and property keys, and the functions it
-- offers, as rows or as one JSONB document, for a client or a tool (a
-- language model's included) to discover the schema.
-- ============================================================================

-- Return all distinct node labels with counts
CREATE OR REPLACE FUNCTION pdb_schema_labels()
RETURNS TABLE(label TEXT, node_count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT node_type AS label, COUNT(*) AS node_count
    FROM pdb_nodes
    GROUP BY node_type
    ORDER BY node_count DESC;
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_schema_labels() IS
'Return all distinct node labels and their counts, for schema discovery.

Examples:
  SELECT * FROM pdb_schema_labels();
';

-- Return all distinct edge types with counts
CREATE OR REPLACE FUNCTION pdb_schema_edge_types()
RETURNS TABLE(edge_type TEXT, edge_count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT edge_type, COUNT(*) AS edge_count
    FROM plexaridb._pdb_scope_edges()
    GROUP BY edge_type
    ORDER BY edge_count DESC;
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_schema_edge_types() IS
'Return all distinct edge types and their counts, for schema discovery.

Examples:
  SELECT * FROM pdb_schema_edge_types();
';

-- Return property keys used per node label (sampled for performance)
CREATE OR REPLACE FUNCTION pdb_schema_node_properties(sample_size INTEGER DEFAULT 100)
RETURNS TABLE(label TEXT, property_key TEXT, sample_count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT sub.node_type AS label, sub.key AS property_key, COUNT(*) AS sample_count
    FROM (
        SELECT node_type, jsonb_object_keys(properties) AS key
        FROM pdb_nodes
        WHERE properties != '{}'::jsonb
        LIMIT sample_size
    ) sub
    GROUP BY sub.node_type, sub.key
    ORDER BY sub.node_type, sample_count DESC;
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_schema_node_properties(INTEGER) IS
'Return property keys observed per node label from a sample.
Useful for LLMs to understand available node attributes.

Examples:
  SELECT * FROM pdb_schema_node_properties();
  SELECT * FROM pdb_schema_node_properties(500);
';

-- Return property keys used per edge type (sampled for performance)
CREATE OR REPLACE FUNCTION pdb_schema_edge_properties(sample_size INTEGER DEFAULT 100)
RETURNS TABLE(edge_type TEXT, property_key TEXT, sample_count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT sub.edge_type, sub.key AS property_key, COUNT(*) AS sample_count
    FROM (
        SELECT edge_type, jsonb_object_keys(properties) AS key
        FROM plexaridb._pdb_scope_edges()
        WHERE properties != '{}'::jsonb
        LIMIT sample_size
    ) sub
    GROUP BY sub.edge_type, sub.key
    ORDER BY sub.edge_type, sample_count DESC;
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_schema_edge_properties(INTEGER) IS
'Return property keys observed per edge type from a sample.

Examples:
  SELECT * FROM pdb_schema_edge_properties();
';

-- Return full schema summary as a single JSONB document (LLM-optimized)
CREATE OR REPLACE FUNCTION pdb_schema_info()
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'node_count', (SELECT COUNT(*) FROM plexaridb._pdb_scope_nodes()),
        'edge_count', (SELECT COUNT(*) FROM plexaridb._pdb_scope_edges()),
        'labels', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'label', label,
                'count', node_count
            ))
            FROM pdb_schema_labels()
        ), '[]'::jsonb),
        'edge_types', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'type', edge_type,
                'count', edge_count
            ))
            FROM pdb_schema_edge_types()
        ), '[]'::jsonb),
        'node_properties', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'label', label,
                'key', property_key,
                'sample_count', sample_count
            ))
            FROM pdb_schema_node_properties(200)
        ), '[]'::jsonb),
        'edge_properties', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'type', edge_type,
                'key', property_key,
                'sample_count', sample_count
            ))
            FROM pdb_schema_edge_properties(200)
        ), '[]'::jsonb),
        'algorithms', (
            SELECT jsonb_agg(proname ORDER BY proname)
            FROM pg_proc
            WHERE proname LIKE 'pdb_%'
        )
    );
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_schema_info() IS
'Return the complete graph schema as a single JSONB document.
A compact snapshot of the graph''s structure, for a client or a language model to read.

Fields:
  node_count    — total node count
  edge_count    — total edge count
  labels        — array of {label, count} for each node type
  edge_types    — array of {type, count} for each edge type
  node_properties — sampled property keys per label
  edge_properties — sampled property keys per edge type
  algorithms    — array of all available pdb_* function names

Examples:
  SELECT pdb_schema_info();
  SELECT pdb_schema_info()->>''node_count'';
';

-- Return available graph algorithms grouped by category
CREATE OR REPLACE FUNCTION pdb_list_algorithms()
RETURNS TABLE(algorithm_name TEXT, description TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT p.proname AS algorithm_name,
           COALESCE(d.description, '') AS description
    FROM pg_proc p
    LEFT JOIN pg_description d ON d.objoid = p.oid
    WHERE p.proname LIKE 'pdb_%'
      AND p.pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'plexaridb')
    ORDER BY p.proname;
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_list_algorithms() IS
'Return all available PlexariDB functions with their descriptions, for a
client or a tool to discover the algorithms it can call.

Examples:
  SELECT * FROM pdb_list_algorithms() WHERE algorithm_name LIKE ''%pagerank%'';
  SELECT * FROM pdb_list_algorithms() LIMIT 20;
';
-- ============================================================================
-- SQL/PGQ Compatibility Layer (SQL:2023 Property Graph Queries)
-- ============================================================================
--
-- Provides SQL/PGQ-compatible syntax alongside PlexariDB's Cypher engine.
-- Translates PGQ MATCH patterns to Cypher and executes them, allowing
-- users familiar with the SQL:2023 standard to query PlexariDB graphs.
--
-- SQL/PGQ standard reference: ISO/IEC 9075-16:2023
-- ============================================================================

-- ============================================================================
-- Property Graph Metadata (CREATE PROPERTY GRAPH emulation)
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_property_graphs (
    graph_name    TEXT PRIMARY KEY,
    description   TEXT,
    vertex_labels TEXT[] NOT NULL DEFAULT '{}',
    edge_labels   TEXT[] NOT NULL DEFAULT '{}',
    config        JSONB DEFAULT '{}',
    created_at    TIMESTAMP DEFAULT NOW()
);

-- Insert 'default' graph that represents the entire pdb_nodes/pdb_edges store
INSERT INTO pdb_property_graphs (graph_name, description)
VALUES ('default', 'Default property graph over all pdb_nodes and pdb_edges')
ON CONFLICT DO NOTHING;

-- ============================================================================
-- Property Graph DDL Functions
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_create_property_graph(
    p_name          TEXT,
    p_vertex_labels TEXT[] DEFAULT '{}',
    p_edge_labels   TEXT[] DEFAULT '{}',
    p_description   TEXT DEFAULT NULL,
    p_config        JSONB DEFAULT '{}'
) RETURNS VOID
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_json_require(p_config, 'object', 'p_config');
    INSERT INTO pdb_property_graphs (graph_name, description, vertex_labels, edge_labels, config)
    VALUES (p_name, p_description, p_vertex_labels, p_edge_labels, p_config)
    ON CONFLICT (graph_name) DO UPDATE
    SET vertex_labels = EXCLUDED.vertex_labels,
        edge_labels   = EXCLUDED.edge_labels,
        description   = EXCLUDED.description,
        config        = EXCLUDED.config;
END
$$;

COMMENT ON FUNCTION pdb_create_property_graph(TEXT, TEXT[], TEXT[], TEXT, JSONB) IS '
Create or replace a named property graph definition (SQL/PGQ DDL emulation).

Emulates CREATE PROPERTY GRAPH from SQL:2023 (ISO/IEC 9075-16).
Defines which vertex labels and edge labels belong to this graph.

Parameters:
  p_name          - Unique graph name (e.g., ''social_network'')
  p_vertex_labels - Array of allowed vertex labels (node_type values)
  p_edge_labels   - Array of allowed edge labels (edge_type values)
  p_description   - Optional description
  p_config        - Optional JSONB configuration

Examples:
  -- Define a social network graph
  SELECT pdb_create_property_graph(
    ''social'',
    ARRAY[''Person'', ''Company''],
    ARRAY[''KNOWS'', ''WORKS_AT''],
    ''Social network with people and companies''
  );

  -- Define a knowledge graph
  SELECT pdb_create_property_graph(
    ''knowledge'',
    ARRAY[''Concept'', ''Entity''],
    ARRAY[''RELATED_TO'', ''IS_A'', ''HAS_PROPERTY'']
  );
';

CREATE OR REPLACE FUNCTION pdb_drop_property_graph(
    p_name TEXT
) RETURNS VOID
LANGUAGE SQL 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    DELETE FROM pdb_property_graphs WHERE graph_name = p_name AND graph_name != 'default';
$$;

COMMENT ON FUNCTION pdb_drop_property_graph(TEXT) IS '
Drop a named property graph definition (SQL/PGQ DDL emulation).

Emulates DROP PROPERTY GRAPH from SQL:2023.
Only removes the metadata definition; does not delete any actual graph data.
The ''default'' graph cannot be dropped.

Parameters:
  p_name - Name of the property graph to drop

Example:
  SELECT pdb_drop_property_graph(''social'');
';

CREATE OR REPLACE FUNCTION pdb_list_property_graphs()
RETURNS TABLE (
    graph_name    TEXT,
    description   TEXT,
    vertex_labels TEXT[],
    edge_labels   TEXT[],
    created_at    TIMESTAMP
)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT graph_name, description, vertex_labels, edge_labels, created_at
    FROM pdb_property_graphs
    ORDER BY graph_name;
$$;

COMMENT ON FUNCTION pdb_list_property_graphs() IS '
List all defined property graphs.

Returns all property graph definitions including the default graph.

Example:
  SELECT * FROM pdb_list_property_graphs();
';

-- ============================================================================
-- PGQ-to-Cypher Translation (C function)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_pgq_to_cypher(
    match_clause   TEXT,
    columns_clause TEXT DEFAULT '*'
) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_pgq_to_cypher'
LANGUAGE C STABLE STRICT;

COMMENT ON FUNCTION pdb_pgq_to_cypher(TEXT, TEXT) IS '
Translate a SQL/PGQ MATCH pattern to Cypher syntax (debug/utility).

Shows the Cypher query that would be generated from a PGQ-style pattern,
without executing it. Useful for understanding and verifying translations.

PGQ pattern syntax supported:
  (var IS Label)                 ->  (var:Label)
  (var IS Label WHERE condition) ->  (var:Label) WHERE condition
  (var:Label)                    ->  (var:Label)  [pass-through]
  -[var IS Type]->               ->  -[var:Type]->
  <-[var IS Type]-               ->  <-[var:Type]-
  -[var IS Type]-                ->  -[var:Type]-
  (IS Label)                     ->  (:Label)     [anonymous]
  -[IS Type]->                   ->  -[:Type]->   [anonymous]

Parameters:
  match_clause   - PGQ-style MATCH pattern
  columns_clause - COLUMNS projection (becomes RETURN clause), default ''*''

Examples:
  -- Simple node-edge-node pattern
  SELECT pdb_pgq_to_cypher(
    ''(p IS Person)-[k IS KNOWS]->(f IS Person)'',
    ''p.name AS person, f.name AS friend''
  );
  -- Returns: MATCH (p:Person)-[k:KNOWS]->(f:Person) RETURN p.name AS person, f.name AS friend

  -- Pattern with inline WHERE
  SELECT pdb_pgq_to_cypher(
    ''(p IS Person WHERE p.name = ''''Alice'''')-[k IS KNOWS]->(f IS Person)'',
    ''f.name AS friend''
  );
  -- Returns: MATCH (p:Person)-[k:KNOWS]->(f:Person) WHERE p.name = ''Alice'' RETURN f.name AS friend

  -- Anonymous patterns
  SELECT pdb_pgq_to_cypher(
    ''(IS Person)-[IS KNOWS]->(f IS Person)'',
    ''f.name''
  );
';

-- ============================================================================
-- GRAPH_TABLE Emulation (C function)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graph_table(
    graph_name     TEXT,
    match_clause   TEXT,
    columns_clause TEXT DEFAULT '*'
) RETURNS SETOF JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_table'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_table(TEXT, TEXT, TEXT) IS '
Execute a SQL/PGQ-style graph query (GRAPH_TABLE emulation).

Emulates the GRAPH_TABLE operator from SQL:2023 (ISO/IEC 9075-16).
Translates PGQ MATCH patterns to Cypher and executes via PlexariDB''s
Cypher engine, returning results as JSONB rows.

Parameters:
  graph_name     - Property graph name (from pdb_create_property_graph),
                   or NULL/''default'' for the entire graph
  match_clause   - SQL/PGQ MATCH pattern
  columns_clause - COLUMNS projection (default ''*'')

SQL/PGQ standard equivalent:
  SELECT person, friend
  FROM GRAPH_TABLE (social
    MATCH (p IS Person WHERE p.name = ''Alice'')
          -[k IS KNOWS]->
          (f IS Person)
    COLUMNS (p.name AS person, f.name AS friend)
  );

PlexariDB equivalent:
  SELECT * FROM pdb_graph_table(
    ''social'',
    ''(p IS Person WHERE p.name = ''''Alice'''')-[k IS KNOWS]->(f IS Person)'',
    ''p.name AS person, f.name AS friend''
  );

More examples:
  -- Query default graph (all data)
  SELECT * FROM pdb_graph_table(
    NULL,
    ''(n IS Person)-[r IS KNOWS]->(m IS Person)'',
    ''n.name AS source, m.name AS target''
  );

  -- Multi-hop pattern
  SELECT * FROM pdb_graph_table(
    ''default'',
    ''(a IS Person)-[IS FRIEND]->(b IS Person)-[IS FRIEND]->(c IS Person)'',
    ''a.name AS person, c.name AS friend_of_friend''
  );

  -- Left-directed edge
  SELECT * FROM pdb_graph_table(
    NULL,
    ''(a IS Person)<-[f IS FOLLOWS]-(b IS Person)'',
    ''a.name, b.name''
  );

  -- Cypher-style colon syntax also accepted
  SELECT * FROM pdb_graph_table(
    NULL,
    ''(p:Person)-[k:KNOWS]->(f:Person)'',
    ''p.name, f.name''
  );
';
-- ============================================================================
-- Semantic SQL Layer for LLM/RAG Integration
--
-- Provides a knowledge-graph-backed semantic layer that helps LLMs generate
-- accurate Cypher and SQL queries. Builds on pdb_schema_*.
--
-- Components:
--   1. Semantic annotations (human descriptions for graph elements)
--   2. Relationship pattern discovery (label→edge→label with cardinalities)
--   3. Query template registry (example queries per domain/pattern)
--   4. Master LLM context builder (optimized JSONB for system prompts)
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Annotations table — persist human-readable descriptions for graph schema
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pdb_semantic_annotations (
    annotation_id   SERIAL PRIMARY KEY,
    entity_type     TEXT NOT NULL CHECK (entity_type IN ('node_label', 'edge_type', 'property')),
    entity_name     TEXT NOT NULL,       -- label or edge type name
    property_name   TEXT,                -- NULL for label/type annotations, set for property annotations
    description     TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS pdb_semantic_annotations_unique_idx
    ON pdb_semantic_annotations (entity_type, entity_name, COALESCE(property_name, ''));

COMMENT ON TABLE pdb_semantic_annotations IS
'Human-readable semantic annotations for graph schema elements.
Used by LLMs to understand what node labels, edge types, and properties mean.';

-- Add or update a semantic annotation
CREATE OR REPLACE FUNCTION pdb_annotate(
    p_entity_type   TEXT,
    p_entity_name   TEXT,
    p_description   TEXT,
    p_property_name TEXT DEFAULT NULL
)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_semantic_annotations (entity_type, entity_name, property_name, description)
    VALUES (p_entity_type, p_entity_name, p_property_name, p_description)
    ON CONFLICT (entity_type, entity_name, (COALESCE(property_name, '')))
    DO UPDATE SET description = EXCLUDED.description, updated_at = now();
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_annotate(TEXT, TEXT, TEXT, TEXT) IS
'Add or update a semantic annotation for a graph schema element.

Parameters:
  entity_type   — ''node_label'', ''edge_type'', or ''property''
  entity_name   — the label or edge type name
  description   — human-readable description of what this element represents
  property_name — (optional) property key when entity_type = ''property''

Examples:
  SELECT pdb_annotate(''node_label'', ''Person'', ''A human individual in the social network'');
  SELECT pdb_annotate(''edge_type'', ''KNOWS'', ''Social connection between two people'');
  SELECT pdb_annotate(''property'', ''Person'', ''Age in years'', ''age'');
';

-- Remove an annotation
CREATE OR REPLACE FUNCTION pdb_remove_annotation(
    p_entity_type   TEXT,
    p_entity_name   TEXT,
    p_property_name TEXT DEFAULT NULL
)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    deleted INTEGER;
BEGIN
    DELETE FROM pdb_semantic_annotations
    WHERE entity_type = p_entity_type
      AND entity_name = p_entity_name
      AND property_name IS NOT DISTINCT FROM p_property_name;
    GET DIAGNOSTICS deleted = ROW_COUNT;
    RETURN deleted > 0;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_remove_annotation(TEXT, TEXT, TEXT) IS
'Remove a semantic annotation. Returns true if annotation existed.

Examples:
  SELECT pdb_remove_annotation(''node_label'', ''Person'');
  SELECT pdb_remove_annotation(''property'', ''Person'', ''age'');
';

-- Retrieve annotations
CREATE OR REPLACE FUNCTION pdb_get_annotations(
    p_entity_type   TEXT DEFAULT NULL,
    p_entity_name   TEXT DEFAULT NULL
)
RETURNS TABLE(entity_type TEXT, entity_name TEXT, property_name TEXT, description TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT a.entity_type, a.entity_name, a.property_name, a.description
    FROM pdb_semantic_annotations a
    WHERE (p_entity_type IS NULL OR a.entity_type = p_entity_type)
      AND (p_entity_name IS NULL OR a.entity_name = p_entity_name)
    ORDER BY a.entity_type, a.entity_name, a.property_name NULLS FIRST;
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_get_annotations(TEXT, TEXT) IS
'Retrieve semantic annotations, optionally filtered by type and name.

Parameters:
  entity_type — filter by ''node_label'', ''edge_type'', or ''property'' (NULL = all)
  entity_name — filter by specific label/type (NULL = all)

Examples:
  SELECT * FROM pdb_get_annotations();
  SELECT * FROM pdb_get_annotations(''node_label'');
  SELECT * FROM pdb_get_annotations(''property'', ''Person'');
';

-- ---------------------------------------------------------------------------
-- 2. Relationship pattern discovery
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_semantic_relationships(
    p_sample_size INTEGER DEFAULT 10000
)
RETURNS TABLE(
    source_label TEXT,
    edge_type    TEXT,
    target_label TEXT,
    edge_count   BIGINT,
    avg_weight   DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT
        sn.node_type AS source_label,
        e.edge_type,
        tn.node_type AS target_label,
        COUNT(*)     AS edge_count,
        AVG(e.weight) AS avg_weight
    FROM (SELECT * FROM plexaridb._pdb_scope_edges() LIMIT p_sample_size) e
    JOIN plexaridb._pdb_scope_nodes() sn ON sn.node_id = e.from_node
    JOIN plexaridb._pdb_scope_nodes() tn ON tn.node_id = e.to_node
    GROUP BY sn.node_type, e.edge_type, tn.node_type
    ORDER BY edge_count DESC;
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_semantic_relationships(INTEGER) IS
'Discover relationship patterns: which node labels connect via which edge types.
Returns (source_label, edge_type, target_label, count, avg_weight).
Essential for LLMs to understand graph topology and generate valid traversals.

Parameters:
  sample_size — max edges to analyze (default 10000, use higher for full accuracy)

Examples:
  SELECT * FROM pdb_semantic_relationships();
  SELECT * FROM pdb_semantic_relationships(100000);
';

-- ---------------------------------------------------------------------------
-- 3. Query template registry — store example queries for LLM reference
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pdb_semantic_examples (
    example_id   SERIAL PRIMARY KEY,
    category     TEXT NOT NULL DEFAULT 'general',  -- domain/use-case category
    description  TEXT NOT NULL,                     -- what this query does (natural language)
    query_text   TEXT NOT NULL,                     -- the actual Cypher or SQL query
    query_lang   TEXT NOT NULL DEFAULT 'cypher' CHECK (query_lang IN ('cypher', 'sql', 'pgq')),
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

COMMENT ON TABLE pdb_semantic_examples IS
'Registry of example queries that LLMs can reference when generating graph queries.
Categories group queries by domain or use case.';

-- Add a query example
CREATE OR REPLACE FUNCTION pdb_semantic_add_example(
    p_description  TEXT,
    p_query_text   TEXT,
    p_category     TEXT DEFAULT 'general',
    p_query_lang   TEXT DEFAULT 'cypher'
)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    INSERT INTO pdb_semantic_examples (category, description, query_text, query_lang)
    VALUES (p_category, p_description, p_query_text, p_query_lang)
    RETURNING example_id;
$$ LANGUAGE SQL;

COMMENT ON FUNCTION pdb_semantic_add_example(TEXT, TEXT, TEXT, TEXT) IS
'Register an example query for LLM reference.

Parameters:
  description — what this query does in natural language
  query_text  — the Cypher/SQL/PGQ query
  category    — grouping category (default ''general'')
  query_lang  — ''cypher'', ''sql'', or ''pgq'' (default ''cypher'')

Examples:
  SELECT pdb_semantic_add_example(
    ''Find friends of a person'',
    ''MATCH (p:Person)-[:KNOWS]->(f:Person) WHERE p.name = $name RETURN f'',
    ''social'', ''cypher''
  );
';

-- Remove a query example
CREATE OR REPLACE FUNCTION pdb_semantic_remove_example(p_example_id INTEGER)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    deleted INTEGER;
BEGIN
    DELETE FROM pdb_semantic_examples WHERE example_id = p_example_id;
    GET DIAGNOSTICS deleted = ROW_COUNT;
    RETURN deleted > 0;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_semantic_remove_example(INTEGER) IS
'Remove a query example by ID. Returns true if it existed.';

-- Retrieve query examples
CREATE OR REPLACE FUNCTION pdb_semantic_get_examples(
    p_category   TEXT DEFAULT NULL,
    p_query_lang TEXT DEFAULT NULL
)
RETURNS TABLE(example_id INTEGER, category TEXT, description TEXT, query_text TEXT, query_lang TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT e.example_id, e.category, e.description, e.query_text, e.query_lang
    FROM pdb_semantic_examples e
    WHERE (p_category IS NULL OR e.category = p_category)
      AND (p_query_lang IS NULL OR e.query_lang = p_query_lang)
    ORDER BY e.category, e.example_id;
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_semantic_get_examples(TEXT, TEXT) IS
'Retrieve query examples, optionally filtered by category and language.

Examples:
  SELECT * FROM pdb_semantic_get_examples();
  SELECT * FROM pdb_semantic_get_examples(''social'');
  SELECT * FROM pdb_semantic_get_examples(NULL, ''cypher'');
';

-- ---------------------------------------------------------------------------
-- 4. Master LLM context builder
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_semantic_context(
    p_include_examples  BOOLEAN DEFAULT true,
    p_include_algorithms BOOLEAN DEFAULT false,
    p_sample_size       INTEGER DEFAULT 10000
)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'graph_summary', jsonb_build_object(
            'node_count', (SELECT COUNT(*) FROM plexaridb._pdb_scope_nodes()),
            'edge_count', (SELECT COUNT(*) FROM plexaridb._pdb_scope_edges()),
            'label_count', (SELECT COUNT(DISTINCT node_type) FROM plexaridb._pdb_scope_nodes()),
            'edge_type_count', (SELECT COUNT(DISTINCT edge_type) FROM plexaridb._pdb_scope_edges())
        ),

        'node_labels', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'label', sub.label,
                'count', sub.node_count,
                'description', sub.description,
                'properties', sub.props
            ) ORDER BY sub.node_count DESC)
            FROM (
                SELECT
                    sl.label,
                    sl.node_count,
                    sa.description,
                    COALESCE((
                        SELECT jsonb_agg(jsonb_build_object(
                            'key', np.property_key,
                            'observed_count', np.sample_count,
                            'description', pa.description
                        ) ORDER BY np.sample_count DESC)
                        FROM pdb_schema_node_properties(200) np
                        LEFT JOIN pdb_semantic_annotations pa
                            ON pa.entity_type = 'property'
                            AND pa.entity_name = sl.label
                            AND pa.property_name = np.property_key
                        WHERE np.label = sl.label
                    ), '[]'::jsonb) AS props
                FROM pdb_schema_labels() sl
                LEFT JOIN pdb_semantic_annotations sa
                    ON sa.entity_type = 'node_label'
                    AND sa.entity_name = sl.label
                    AND sa.property_name IS NULL
            ) sub
        ), '[]'::jsonb),

        'edge_types', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'type', sub.edge_type,
                'count', sub.edge_count,
                'description', sub.description,
                'properties', sub.props
            ) ORDER BY sub.edge_count DESC)
            FROM (
                SELECT
                    et.edge_type,
                    et.edge_count,
                    sa.description,
                    COALESCE((
                        SELECT jsonb_agg(jsonb_build_object(
                            'key', ep.property_key,
                            'observed_count', ep.sample_count
                        ) ORDER BY ep.sample_count DESC)
                        FROM pdb_schema_edge_properties(200) ep
                        WHERE ep.edge_type = et.edge_type
                    ), '[]'::jsonb) AS props
                FROM pdb_schema_edge_types() et
                LEFT JOIN pdb_semantic_annotations sa
                    ON sa.entity_type = 'edge_type'
                    AND sa.entity_name = et.edge_type
                    AND sa.property_name IS NULL
            ) sub
        ), '[]'::jsonb),

        'relationships', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'source', source_label,
                'edge', r.edge_type,
                'target', target_label,
                'count', edge_count,
                'avg_weight', ROUND(avg_weight::NUMERIC, 4)
            ) ORDER BY edge_count DESC)
            FROM pdb_semantic_relationships(p_sample_size) r
        ), '[]'::jsonb),

        'query_examples', CASE WHEN p_include_examples THEN COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'category', e.category,
                'description', e.description,
                'query', e.query_text,
                'language', e.query_lang
            ) ORDER BY e.category, e.example_id)
            FROM pdb_semantic_examples e
        ), '[]'::jsonb) ELSE '[]'::jsonb END,

        'capabilities', jsonb_build_object(
            'query_languages', jsonb_build_array('cypher', 'sql', 'pgq'),
            'features', jsonb_build_array(
                'graph_traversal', 'shortest_path', 'pagerank', 'community_detection',
                'vector_search', 'graphrag', 'cypher_engine', 'bolt_protocol'
            ),
            'algorithm_count', (
                SELECT COUNT(*) FROM pg_proc
                WHERE proname LIKE 'pdb_%'
                AND pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'plexaridb')
            )
        ),

        'algorithms', CASE WHEN p_include_algorithms THEN COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'name', a.algorithm_name,
                'description', a.description
            ) ORDER BY a.algorithm_name)
            FROM pdb_list_algorithms() a
            WHERE a.description != ''
        ), '[]'::jsonb) ELSE NULL END
    );
$$ LANGUAGE SQL STABLE;

COMMENT ON FUNCTION pdb_semantic_context(BOOLEAN, BOOLEAN, INTEGER) IS
'Generate a comprehensive JSONB context document for LLM system prompts.
Combines schema info, relationship patterns, annotations, and query examples
into a single document optimized for LLM consumption.

Parameters:
  include_examples   — include registered query examples (default true)
  include_algorithms — include full algorithm list with descriptions (default false, large)
  sample_size        — relationship sampling limit (default 10000)

Output structure:
  graph_summary     — counts of nodes, edges, labels, types
  node_labels       — labels with counts, descriptions, property schemas
  edge_types        — edge types with counts, descriptions, properties
  relationships     — discovered (source_label)→[edge_type]→(target_label) patterns
  query_examples    — registered example queries by category
  capabilities      — supported query languages, features, algorithm count
  algorithms        — (optional) full algorithm list with descriptions

Examples:
  SELECT pdb_semantic_context();
  SELECT pdb_semantic_context(true, true);
  SELECT jsonb_pretty(pdb_semantic_context());
';

-- ---------------------------------------------------------------------------
-- 5. Auto-generate annotations from graph data (bootstrap helper)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_semantic_auto_annotate()
RETURNS TABLE(entity_type TEXT, entity_name TEXT, description TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    rec RECORD;
    desc_text TEXT;
    prop_keys TEXT;
    rel_summary TEXT;
BEGIN
    -- Auto-annotate node labels
    FOR rec IN
        SELECT sl.label, sl.node_count
        FROM pdb_schema_labels() sl
        LEFT JOIN pdb_semantic_annotations sa
            ON sa.entity_type = 'node_label' AND sa.entity_name = sl.label AND sa.property_name IS NULL
        WHERE sa.annotation_id IS NULL  -- skip already-annotated
    LOOP
        -- Gather property keys for this label
        SELECT string_agg(np.property_key, ', ' ORDER BY np.sample_count DESC)
        INTO prop_keys
        FROM pdb_schema_node_properties(200) np
        WHERE np.label = rec.label;

        -- Gather relationship summary
        SELECT string_agg(
            CASE
                WHEN r.source_label = rec.label THEN '-[' || r.edge_type || ']->' || r.target_label
                ELSE r.source_label || '-[' || r.edge_type || ']->'
            END, ', '
            ORDER BY r.edge_count DESC
        )
        INTO rel_summary
        FROM pdb_semantic_relationships(10000) r
        WHERE r.source_label = rec.label OR r.target_label = rec.label
        LIMIT 5;

        desc_text := 'Node type with ' || rec.node_count || ' instances';
        IF prop_keys IS NOT NULL THEN
            desc_text := desc_text || '. Properties: ' || prop_keys;
        END IF;
        IF rel_summary IS NOT NULL THEN
            desc_text := desc_text || '. Relationships: ' || rel_summary;
        END IF;

        INSERT INTO pdb_semantic_annotations (entity_type, entity_name, description)
        VALUES ('node_label', rec.label, desc_text)
        ON CONFLICT (entity_type, entity_name, (COALESCE(property_name, ''))) DO NOTHING;

        entity_type := 'node_label';
        entity_name := rec.label;
        description := desc_text;
        RETURN NEXT;
    END LOOP;

    -- Auto-annotate edge types
    FOR rec IN
        SELECT et.edge_type, et.edge_count
        FROM pdb_schema_edge_types() et
        LEFT JOIN pdb_semantic_annotations sa
            ON sa.entity_type = 'edge_type' AND sa.entity_name = et.edge_type AND sa.property_name IS NULL
        WHERE sa.annotation_id IS NULL
    LOOP
        -- Gather endpoints
        SELECT string_agg(
            r.source_label || ' → ' || r.target_label || ' (' || r.edge_count || ')',
            ', ' ORDER BY r.edge_count DESC
        )
        INTO rel_summary
        FROM pdb_semantic_relationships(10000) r
        WHERE r.edge_type = rec.edge_type
        LIMIT 5;

        desc_text := 'Edge type with ' || rec.edge_count || ' instances';
        IF rel_summary IS NOT NULL THEN
            desc_text := desc_text || '. Connects: ' || rel_summary;
        END IF;

        INSERT INTO pdb_semantic_annotations (entity_type, entity_name, description)
        VALUES ('edge_type', rec.edge_type, desc_text)
        ON CONFLICT (entity_type, entity_name, (COALESCE(property_name, ''))) DO NOTHING;

        entity_type := 'edge_type';
        entity_name := rec.edge_type;
        description := desc_text;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_semantic_auto_annotate() IS
'Automatically generate semantic annotations from graph structure.
Analyzes node labels and edge types to create descriptions based on
property keys, instance counts, and relationship patterns.
Only annotates elements that don''t already have manual annotations.

Examples:
  SELECT * FROM pdb_semantic_auto_annotate();
';

-- ---------------------------------------------------------------------------
-- 6. Natural language schema search — find relevant schema elements by keyword
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_semantic_search(
    p_query TEXT
)
RETURNS TABLE(
    match_type  TEXT,
    match_name  TEXT,
    relevance   TEXT,
    description TEXT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    query_lower TEXT := lower(p_query);
BEGIN
    -- Search node labels (from graph data + annotations)
    RETURN QUERY
    SELECT DISTINCT ON (combined.match_name)
        combined.match_type,
        combined.match_name,
        combined.relevance,
        combined.description
    FROM (
        -- From actual graph data
        SELECT
            'node_label'::TEXT AS match_type,
            sl.label AS match_name,
            CASE
                WHEN lower(sl.label) = query_lower THEN 'exact'
                WHEN lower(sl.label) LIKE '%' || query_lower || '%' THEN 'partial'
                ELSE 'annotation'
            END AS relevance,
            COALESCE(sa.description, 'Node type with ' || sl.node_count || ' instances') AS description
        FROM pdb_schema_labels() sl
        LEFT JOIN pdb_semantic_annotations sa
            ON sa.entity_type = 'node_label' AND sa.entity_name = sl.label AND sa.property_name IS NULL
        WHERE lower(sl.label) LIKE '%' || query_lower || '%'
           OR lower(COALESCE(sa.description, '')) LIKE '%' || query_lower || '%'
        UNION ALL
        -- From annotations only (elements not currently in graph)
        SELECT
            sa.entity_type,
            sa.entity_name,
            CASE
                WHEN lower(sa.entity_name) = query_lower THEN 'exact'
                WHEN lower(sa.entity_name) LIKE '%' || query_lower || '%' THEN 'partial'
                ELSE 'annotation'
            END,
            sa.description
        FROM pdb_semantic_annotations sa
        WHERE sa.entity_type = 'node_label'
          AND sa.property_name IS NULL
          AND (lower(sa.entity_name) LIKE '%' || query_lower || '%'
               OR lower(sa.description) LIKE '%' || query_lower || '%')
    ) combined
    ORDER BY combined.match_name, combined.relevance;

    -- Search edge types (from graph data + annotations)
    RETURN QUERY
    SELECT DISTINCT ON (combined.match_name)
        combined.match_type,
        combined.match_name,
        combined.relevance,
        combined.description
    FROM (
        SELECT
            'edge_type'::TEXT AS match_type,
            et.edge_type AS match_name,
            CASE
                WHEN lower(et.edge_type) = query_lower THEN 'exact'
                WHEN lower(et.edge_type) LIKE '%' || query_lower || '%' THEN 'partial'
                ELSE 'annotation'
            END AS relevance,
            COALESCE(sa.description, 'Edge type with ' || et.edge_count || ' instances') AS description
        FROM pdb_schema_edge_types() et
        LEFT JOIN pdb_semantic_annotations sa
            ON sa.entity_type = 'edge_type' AND sa.entity_name = et.edge_type AND sa.property_name IS NULL
        WHERE lower(et.edge_type) LIKE '%' || query_lower || '%'
           OR lower(COALESCE(sa.description, '')) LIKE '%' || query_lower || '%'
        UNION ALL
        SELECT
            sa.entity_type,
            sa.entity_name,
            CASE
                WHEN lower(sa.entity_name) = query_lower THEN 'exact'
                WHEN lower(sa.entity_name) LIKE '%' || query_lower || '%' THEN 'partial'
                ELSE 'annotation'
            END,
            sa.description
        FROM pdb_semantic_annotations sa
        WHERE sa.entity_type = 'edge_type'
          AND sa.property_name IS NULL
          AND (lower(sa.entity_name) LIKE '%' || query_lower || '%'
               OR lower(sa.description) LIKE '%' || query_lower || '%')
    ) combined
    ORDER BY combined.match_name, combined.relevance;

    -- Search properties (from graph data + annotations)
    RETURN QUERY
    SELECT DISTINCT ON (combined.match_name)
        combined.match_type,
        combined.match_name,
        combined.relevance,
        combined.description
    FROM (
        SELECT
            'property'::TEXT AS match_type,
            np.label || '.' || np.property_key AS match_name,
            CASE
                WHEN lower(np.property_key) = query_lower THEN 'exact'
                WHEN lower(np.property_key) LIKE '%' || query_lower || '%' THEN 'partial'
                ELSE 'annotation'
            END AS relevance,
            COALESCE(sa.description, 'Property on ' || np.label || ' (' || np.sample_count || ' samples)') AS description
        FROM pdb_schema_node_properties(200) np
        LEFT JOIN pdb_semantic_annotations sa
            ON sa.entity_type = 'property' AND sa.entity_name = np.label AND sa.property_name = np.property_key
        WHERE lower(np.property_key) LIKE '%' || query_lower || '%'
           OR lower(COALESCE(sa.description, '')) LIKE '%' || query_lower || '%'
        UNION ALL
        SELECT
            sa.entity_type,
            sa.entity_name || '.' || sa.property_name,
            CASE
                WHEN lower(sa.property_name) = query_lower THEN 'exact'
                WHEN lower(sa.property_name) LIKE '%' || query_lower || '%' THEN 'partial'
                ELSE 'annotation'
            END,
            sa.description
        FROM pdb_semantic_annotations sa
        WHERE sa.entity_type = 'property'
          AND sa.property_name IS NOT NULL
          AND (lower(sa.property_name) LIKE '%' || query_lower || '%'
               OR lower(sa.description) LIKE '%' || query_lower || '%')
    ) combined
    ORDER BY combined.match_name, combined.relevance;

    -- Search query examples
    RETURN QUERY
    SELECT
        'example'::TEXT,
        e.category || '#' || e.example_id,
        'content'::TEXT,
        e.description
    FROM pdb_semantic_examples e
    WHERE lower(e.description) LIKE '%' || query_lower || '%'
       OR lower(e.query_text) LIKE '%' || query_lower || '%';
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION pdb_semantic_search(TEXT) IS
'Search graph schema elements by keyword. Searches labels, edge types,
properties, annotations, and query examples.

Returns matches ranked by relevance (exact > partial > annotation match).
Useful for LLMs to discover relevant schema elements given a natural language query.

Parameters:
  query — search keyword or phrase

Examples:
  SELECT * FROM pdb_semantic_search(''person'');
  SELECT * FROM pdb_semantic_search(''friend'');
  SELECT * FROM pdb_semantic_search(''pagerank'');
';
-- ============================================================================
-- Batch Import Functions (C implementations in src/engine/storage/batch_import.c)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_batch_create_nodes(
    node_ids BIGINT[],
    labels TEXT[],
    properties JSONB[]
) RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_batch_create_nodes'
LANGUAGE C STRICT;

-- Multi-label variant: `labels` is a JSON array of label arrays, one per node
-- (e.g. [["Person","Actor"],["Movie"]]), so each node keeps its FULL label set
-- and Cypher can match on any of them.  The first label of each set becomes
-- node_type.  Use this for Neo4j imports, where multi-label nodes are common;
-- the TEXT[] variant above stores only a single label.
CREATE OR REPLACE FUNCTION pdb_batch_create_nodes(
    node_ids BIGINT[],
    labels JSONB,
    properties JSONB[]
) RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_batch_create_nodes_labeled'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_batch_create_edges(
    from_nodes BIGINT[],
    to_nodes BIGINT[],
    labels TEXT[],
    properties JSONB[]
) RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_batch_create_edges'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_import_json(
    data JSONB
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_import_json'
LANGUAGE C STRICT;

CREATE OR REPLACE FUNCTION pdb_multi_source_import(
    data JSONB
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_multi_source_import'
LANGUAGE C STRICT;

-- ============================================================================
-- pdb_graph_bulk_load
--
-- Primary write API for graphs derived from upstream pipelines.  The
-- caller hands over SQL queries that describe rows to load; the loader
-- runs them as INSERT...SELECT into pdb_nodes / pdb_edges and triggers a
-- CSR rebuild on completion.  The motion is plain Postgres bulk INSERT,
-- not a custom loader — Postgres moves rows quickly under MVCC.
--
-- Implemented in PL/pgSQL because every step delegates to INSERT...SELECT
-- or to an existing C-level entry point; no step needs C.
--
-- Source-query shapes (column names matter, not order; missing optional
-- columns get sensible defaults):
--
--   nodes_query columns:
--     node_id BIGINT      — primary key
--     node_labels TEXT[]  — label set (NULL → '{}')
--     node_type TEXT      — back-compat single-label (NULL → first label)
--     properties JSONB    — properties (NULL → '{}')
--     vector_embedding REAL[] — optional embedding for hybrid path
--
--   edges_query columns:
--     from_node BIGINT    — required
--     to_node   BIGINT    — required
--     edge_type TEXT      — required
--     edge_id   BIGINT    — optional (DEFAULT nextval(pdb_edge_id_seq))
--     properties JSONB    — optional ('{}')
--     weight REAL         — optional (1.0)
--
-- mode:
--   'append'  (default) — add to whatever's already there
--   'replace'           — before inserting, delete this graph's edges and
--                          memberships (the default-graph bit or the
--                          pdb_node_graphs rows), then the nodes that are
--                          left in no graph.  Scoped DELETEs, not TRUNCATE:
--                          other graphs are not disturbed.
--
-- Returns a jsonb summary so callers can log / monitor:
--   {nodes_loaded, edges_loaded, csr_rebuilt, elapsed_ms, mode,
--    graph_name}
--
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graph_bulk_load(
    edges_query        TEXT,
    nodes_query        TEXT DEFAULT NULL,
    graph_name         TEXT DEFAULT 'default',
    mode               TEXT DEFAULT 'append',
    rebuild_csr        BOOLEAN DEFAULT TRUE
) RETURNS JSONB
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_start_ts        TIMESTAMP := clock_timestamp();
    v_graph_id        INTEGER;
    v_nodes_loaded    BIGINT := 0;
    v_edges_loaded    BIGINT := 0;
    v_csr_rebuilt     BOOLEAN := FALSE;
    v_elapsed_ms      DOUBLE PRECISION;
    v_mode            TEXT := lower(mode);
    -- Read-only graph lookup for the replace-mode mapped check below.
    -- Separate from v_graph_id, which is resolved later and auto-creates.
    v_mapped_check_id INTEGER;
    -- The column names a source query returns, the required ones it does
    -- not return, and the select list built from them.
    v_cols            TEXT[];
    v_missing         TEXT;
    v_select          TEXT;
BEGIN
    -- An owner's tool: it creates a graph, deletes and inserts its
    -- memberships in bulk, and rebuilds the store.
    PERFORM pdb_tenant_refuse_tool('pdb_graph_bulk_load');
    IF v_mode NOT IN ('append', 'replace') THEN
        RAISE EXCEPTION 'pdb_graph_bulk_load: mode must be ''append'' or ''replace'', got %', mode
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Replace mode cannot run on a registered Mapped Graph, so refuse
    -- here and say why.
    --
    -- Replace clears the graph's edges (four deletion statements below),
    -- and the Mapped Graph write guard refuses any delete touching a
    -- synced edge.  The guard RAISES rather than skipping, so without this
    -- check the load would abort deep inside itself with an error naming
    -- an EDGE TYPE -- `cannot modify C_PID_FKEY edges` -- which says nothing
    -- about replace mode, about the graph being registered, or about what
    -- to do instead.  Nothing would be lost (the transaction aborts
    -- cleanly); the cost would be diagnosis.
    --
    -- This is a capability boundary, not a bug in either side: the sync
    -- OWNS the FK-derived edges, so "wipe and reload this graph" has no
    -- meaning for the half of it that registration regenerates.  Refusing
    -- early keeps that boundary honest.  Replacing only what the sync
    -- does not own would give `replace` a second meaning on registered
    -- graphs, which is a user-visible semantic change this function does
    -- not make by default.
    --
    -- KEYED ON A SYNC-OWNED ROW ACTUALLY BEING PRESENT, not on the graph
    -- merely being registered.  Registration is only a CORRELATE of the
    -- condition that breaks replace, and the two genuinely diverge: a
    -- graph registered over source tables that were EMPTY at registration
    -- time has mappings and no synced data, so nothing in it is the
    -- sync's to protect.  Refusing there would take away a call that
    -- works -- a caller who appended their own rows could not reload
    -- them (a graph with mapping rows and no sync-owned node accepts an
    -- append, then a replace).
    --
    -- Decide from an established fact, never from a correlate of it.  The
    -- authoritative fact is the one the write guard itself uses: does this
    -- graph hold a row the sync owns?
    -- Both halves are tested, because either alone is escapable -- a
    -- node-only registration has no edges, and a graph can hold synced
    -- edges whose endpoints were removed from the map.
    --
    -- Resolved by graph_id, shared with the rest of the function, so the
    -- predicate cannot key on a name whose pdb_graphs row was recreated
    -- under a different id.
    --
    -- Placed before graph auto-create and before any write, so a refused
    -- call has no side effects at all.  The lookup below is deliberately
    -- read-only: it does NOT create the graph, so refusing cannot leave a
    -- row behind.
    IF v_mode = 'replace' THEN
        SELECT graph_id INTO v_mapped_check_id FROM pdb_graphs
         WHERE pdb_graphs.graph_name = pdb_graph_bulk_load.graph_name;

        IF v_mapped_check_id IS NOT NULL
           AND (EXISTS (SELECT 1
                          FROM pdb_mapped_node_map m
                          JOIN pdb_nodes n ON n.node_id = m.node_id
                         WHERE n.graph_id = v_mapped_check_id)
             OR EXISTS (SELECT 1
                          FROM pdb_mapped_graph_mappings gm
                          JOIN pdb_edges e
                            ON e.graph_id = gm.graph_id
                           AND e.edge_type = gm.edge_type
                         WHERE gm.mapping_type = 'edge'
                           AND gm.graph_id = v_mapped_check_id))
        THEN
            RAISE EXCEPTION
                'pdb_graph_bulk_load: replace mode is not supported on mapped graph "%"',
                pdb_graph_bulk_load.graph_name
                USING ERRCODE = 'feature_not_supported',
                      DETAIL  = 'It holds rows synced from the source tables, and the '
                                'Mapped Graph write guard refuses to delete them.',
                      HINT    = 'Write to the source tables and run '
                                'pdb_mapped_graph_refresh(), or drop the registration '
                                'with pdb_mapped_graph_drop() first.';
        END IF;
    END IF;

    -- Resolve graph_id; auto-create the named graph for ergonomics
    -- (matches the rest of the multigraph API).  Default graph
    -- already exists from 001_schema.sql.
    SELECT graph_id INTO v_graph_id FROM pdb_graphs WHERE pdb_graphs.graph_name = pdb_graph_bulk_load.graph_name;
    IF v_graph_id IS NULL THEN
        INSERT INTO pdb_graphs (graph_name) VALUES (pdb_graph_bulk_load.graph_name)
            RETURNING graph_id INTO v_graph_id;
    END IF;

    IF v_mode = 'replace' THEN
        -- Scoped replace: only rows in THIS graph.  Multi-graph datasets
        -- aren't disturbed.
        -- pdb-edge-delete-ok: 'replace' import mode, which the caller
        -- selects explicitly to wipe and reload this graph. Deleting
        -- user-created edges is the requested semantics, not collateral.
        DELETE FROM pdb_edges_topology WHERE graph_id = v_graph_id;
        IF v_graph_id = 1 THEN
            UPDATE pdb_nodes SET in_default = false
             WHERE graph_id = 1 AND in_default;
        ELSE
            DELETE FROM pdb_node_graphs WHERE graph_id = v_graph_id;
        END IF;
        -- Nodes that no longer belong to any graph are removed.
        -- Incident edges first: the FK (and its guard trigger) require
        -- edge rows to go before their endpoints.
        -- pdb-edge-delete-ok: FK-forced cascade for nodes the replace just
        -- orphaned; an edge cannot outlive its endpoint.
        DELETE FROM pdb_edges_topology e
        WHERE EXISTS (SELECT 1 FROM pdb_nodes n
                      WHERE n.graph_id = v_graph_id
                        AND NOT n.in_default
                        AND NOT EXISTS (SELECT 1 FROM pdb_node_graphs ng
                                        WHERE ng.node_id = n.node_id)
                        AND (e.from_node = n.node_id OR e.to_node = n.node_id));
        DELETE FROM pdb_nodes
        WHERE graph_id = v_graph_id
          AND NOT in_default
          AND NOT EXISTS (SELECT 1 FROM pdb_node_graphs ng
                          WHERE ng.node_id = pdb_nodes.node_id);
    END IF;

    -- ---- Nodes ------------------------------------------------------
    -- Optional: caller may build the graph from edges only and rely on
    -- node-from-edges synthesis below.
    --
    -- The nodes query returns node_id, and any of node_labels, node_type,
    -- properties and vector_embedding the data has.  The loader reads the
    -- columns by name; one the query does not return is read as NULL and
    -- takes its default below.
    --
    -- The query runs once, into a temp table that the three writes below
    -- read: the nodes, their embeddings and their membership.  The casts
    -- fix each column's type there, so a bare NULL projected for an absent
    -- column takes that column's type.
    IF nodes_query IS NOT NULL THEN
        -- Its column names, read from a temporary view over it: creating
        -- the view parses the query without running it, and needs the
        -- caller's TEMP privilege on the database, as the temp table below
        -- does.  A view's columns need names of their own, and so does a
        -- source column read by name.
        BEGIN
            EXECUTE format('CREATE TEMP VIEW _pdb_bulk_source WITH (security_invoker = true) AS SELECT * FROM (%s) AS src',
                           nodes_query);
        EXCEPTION WHEN duplicate_column THEN
            RAISE EXCEPTION 'pdb_graph_bulk_load: nodes_query returns two columns of one name'
                USING ERRCODE = 'duplicate_column', DETAIL = SQLERRM,
                      HINT = 'Give each column the query returns a name of its own.';
        END;
        SELECT array_agg(a.attname::text) INTO v_cols
          FROM pg_attribute a
         WHERE a.attrelid = 'pg_temp._pdb_bulk_source'::regclass
           AND a.attnum > 0 AND NOT a.attisdropped;
        v_cols := COALESCE(v_cols, '{}'::text[]);
        DROP VIEW pg_temp._pdb_bulk_source;
        IF NOT 'node_id' = ANY (v_cols) THEN
            RAISE EXCEPTION 'pdb_graph_bulk_load: nodes_query does not return node_id'
                USING ERRCODE = 'undefined_column';
        END IF;
        SELECT string_agg(CASE WHEN c.name = ANY (v_cols)
                               THEN format('src.%I::%s AS %I', c.name, c.typ, c.name)
                               ELSE format('NULL::%s AS %I', c.typ, c.name) END,
                          ', ' ORDER BY c.ord)
          INTO v_select
          FROM (VALUES (1, 'node_id', 'bigint'), (2, 'node_type', 'text'),
                       (3, 'node_labels', 'text[]'), (4, 'properties', 'jsonb'),
                       (5, 'vector_embedding', 'real[]')) AS c(ord, name, typ);
        EXECUTE format($f$
            CREATE TEMP TABLE _pdb_bulk_nodes ON COMMIT DROP AS
            SELECT %s
            FROM (%s) AS src
        $f$, v_select, nodes_query);

        -- The ids that exist are updated, the rest inserted: ON CONFLICT
        -- needs a b-tree key, which the node table on the graph access
        -- method does not have.  The insert's NOT EXISTS reads the
        -- statement's snapshot, so the rows the update changes are not
        -- inserted again.  The count is both.
        WITH src AS (
            SELECT s.node_id,
                   COALESCE(s.node_type,
                            CASE WHEN cardinality(s.node_labels) > 0 THEN s.node_labels[1]
                                 ELSE 'Node' END) AS node_type,
                   COALESCE(s.node_labels, '{}'::text[]) AS node_labels,
                   COALESCE(s.properties, '{}'::jsonb) AS properties
            FROM pg_temp._pdb_bulk_nodes AS s
        ),
        upd AS (
            UPDATE pdb_nodes n
               SET node_labels = src.node_labels,
                   node_type   = src.node_type,
                   properties  = src.properties,
                   updated_at  = NOW()
              FROM src
             WHERE n.node_id = src.node_id
            RETURNING 1
        ),
        ins AS (
            INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
            SELECT src.node_id, src.node_type, src.node_labels, src.properties, v_graph_id
              FROM src
             WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = src.node_id)
            RETURNING 1
        )
        SELECT (SELECT count(*) FROM upd) + (SELECT count(*) FROM ins)
          INTO v_nodes_loaded;

        -- Embeddings go to pdb_node_embeddings, after the nodes they
        -- reference.  A NULL vector_embedding keeps the node's existing
        -- embedding rather than clearing it.
        INSERT INTO pdb_node_embeddings (nid, embedding)
        SELECT src.node_id, src.vector_embedding
        FROM pg_temp._pdb_bulk_nodes AS src
        WHERE src.vector_embedding IS NOT NULL
        ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

        -- Membership so the multigraph reader sees them: the bit for the
        -- default graph (new rows already have it from the insert hook;
        -- this catches the rows the update changed), a junction
        -- row for a named graph.
        IF v_graph_id = 1 THEN
            UPDATE pdb_nodes n SET in_default = true
             WHERE NOT n.in_default
               AND n.node_id IN (SELECT src.node_id FROM pg_temp._pdb_bulk_nodes AS src);
        ELSE
            INSERT INTO pdb_node_graphs (node_id, graph_id)
            SELECT src.node_id, v_graph_id
            FROM pg_temp._pdb_bulk_nodes AS src
            ON CONFLICT (node_id, graph_id) DO NOTHING;
        END IF;

        DROP TABLE pg_temp._pdb_bulk_nodes;
    END IF;

    -- ---- Edges ------------------------------------------------------
    -- Edge endpoints that don't exist as nodes yet get auto-created with
    -- empty labels — same forgiveness pdb_cypher CREATE has, applied at
    -- bulk scale so the caller doesn't have to pre-stage every node.
    --
    -- The edges query returns from_node, to_node and edge_type, and any of
    -- edge_id, properties and weight.  One of those three the query does
    -- not return is read as NULL and takes its default below: a new edge
    -- id, no properties, weight 1.
    IF edges_query IS NULL THEN
        RAISE EXCEPTION 'pdb_graph_bulk_load: edges_query is required'
            USING ERRCODE = 'null_value_not_allowed';
    END IF;
    -- Its column names, read from a temporary view over it: creating
    -- the view parses the query without running it, and needs the
    -- caller's TEMP privilege on the database.  A view's columns need
    -- names of their own, and so does a source column read by name.
    BEGIN
        EXECUTE format('CREATE TEMP VIEW _pdb_bulk_source WITH (security_invoker = true) AS SELECT * FROM (%s) AS src',
                       edges_query);
    EXCEPTION WHEN duplicate_column THEN
        RAISE EXCEPTION 'pdb_graph_bulk_load: edges_query returns two columns of one name'
            USING ERRCODE = 'duplicate_column', DETAIL = SQLERRM,
                  HINT = 'Give each column the query returns a name of its own.';
    END;
    SELECT array_agg(a.attname::text) INTO v_cols
      FROM pg_attribute a
     WHERE a.attrelid = 'pg_temp._pdb_bulk_source'::regclass
       AND a.attnum > 0 AND NOT a.attisdropped;
    -- A query of no columns has no attribute rows: an empty list, so the
    -- required columns are reported missing rather than read as NULL.
    v_cols := COALESCE(v_cols, '{}'::text[]);
    DROP VIEW pg_temp._pdb_bulk_source;
    SELECT string_agg(c.name, ', ' ORDER BY c.ord)
               FILTER (WHERE c.required AND NOT c.name = ANY (v_cols)),
           string_agg(CASE WHEN c.name = ANY (v_cols)
                           THEN format('src.%I', c.name)
                           ELSE format('NULL::%s AS %I', c.typ, c.name) END,
                      ', ' ORDER BY c.ord)
      INTO v_missing, v_select
      FROM (VALUES (1, 'from_node', 'bigint', true), (2, 'to_node', 'bigint', true),
                   (3, 'edge_type', 'text', true), (4, 'edge_id', 'bigint', false),
                   (5, 'properties', 'jsonb', false), (6, 'weight', 'real', false))
           AS c(ord, name, typ, required);
    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'pdb_graph_bulk_load: edges_query does not return %', v_missing
            USING ERRCODE = 'undefined_column';
    END IF;
    EXECUTE format($f$
        WITH src AS (SELECT %s FROM (%s) AS src),
        endpoints AS (
            SELECT DISTINCT from_node AS node_id FROM src
            UNION
            SELECT DISTINCT to_node FROM src
        ),
        synth_nodes AS (
            INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
            SELECT e.node_id, 'Node', '{}'::text[], '{}'::jsonb, %L::int
            FROM endpoints e
            WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.node_id)
            RETURNING node_id
        ),
        synth_membership AS (
            INSERT INTO pdb_node_graphs (node_id, graph_id)
            SELECT e.node_id, %L::int FROM endpoints e
            WHERE %L::int <> 1
            ON CONFLICT (node_id, graph_id) DO NOTHING
            RETURNING 1
        ),
        default_membership AS (
            UPDATE pdb_nodes n SET in_default = true
            FROM endpoints e
            WHERE n.node_id = e.node_id AND NOT n.in_default AND %L::int = 1
            RETURNING 1
        ),
        -- The edge row is split: topology for every edge, a payload row
        -- only where there is a property or a non-default weight.  The
        -- payload goes first, so the topology triggers that read
        -- properties see them.
        keyed AS (
            SELECT COALESCE(src.edge_id, pdb_next_edge_id()) AS edge_id,
                   src.from_node, src.to_node,
                   pdb_edge_type_id(src.edge_type) AS edge_type_id,
                   COALESCE(src.properties, '{}'::jsonb) AS properties,
                   CASE WHEN src.weight IS NULL OR src.weight = 1.0 THEN NULL
                        ELSE src.weight::real END AS weight
            FROM (SELECT * FROM src) src
        ),
        payload AS (
            INSERT INTO pdb_edge_payload (edge_id, properties, weight)
            SELECT k.edge_id, k.properties, k.weight FROM keyed k
            WHERE k.properties <> '{}'::jsonb OR k.weight IS NOT NULL
            RETURNING 1
        )
        INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id, in_default)
        SELECT k.edge_id, k.from_node, k.to_node, k.edge_type_id, %L::int, %L::int = 1
        FROM keyed k
    $f$, v_select, edges_query, v_graph_id, v_graph_id, v_graph_id, v_graph_id, v_graph_id, v_graph_id);

    GET DIAGNOSTICS v_edges_loaded = ROW_COUNT;

    -- Refresh sequence so caller-provided IDs don't collide on next
    -- nextval().  setval(_, V, false) means "next nextval() returns V",
    -- so the argument is MAX(id) + 1.  (currval would require nextval to
    -- have been called in this session, which a fresh-loader session has
    -- not.)
    -- A store-backed table answers its largest id from the store (the base's
    -- last, the delta's and this transaction's), not from a scan.
    PERFORM setval('pdb_node_id_seq',
                   CASE WHEN _pdb_rel_is_store_backed('pdb_nodes')
                        THEN pdb_store_max_node_id()
                        ELSE COALESCE((SELECT MAX(node_id) FROM pdb_nodes), 0) END + 1,
                   false);
    PERFORM setval('pdb_edge_id_seq',
                   CASE WHEN _pdb_rel_is_store_backed('pdb_edges_topology')
                        THEN pdb_store_max_edge_id()
                        ELSE COALESCE((SELECT MAX(edge_id) FROM pdb_edges_topology), 0) END + 1,
                   false);

    -- ---- CSR rebuild ------------------------------------------------
    IF rebuild_csr THEN
        PERFORM pdb_graph_store_build();
        v_csr_rebuilt := TRUE;
    END IF;

    v_elapsed_ms := EXTRACT(EPOCH FROM (clock_timestamp() - v_start_ts)) * 1000.0;

    RETURN jsonb_build_object(
        'graph_name',         pdb_graph_bulk_load.graph_name,
        'graph_id',           v_graph_id,
        'mode',               v_mode,
        'nodes_loaded',       v_nodes_loaded,
        'edges_loaded',       v_edges_loaded,
        'csr_rebuilt',        v_csr_rebuilt,
        'elapsed_ms',         round(v_elapsed_ms::numeric, 1)
    );
END
$$;

COMMENT ON FUNCTION pdb_graph_bulk_load(TEXT, TEXT, TEXT, TEXT, BOOLEAN) IS
'Bulk-load a graph from SQL source queries.
edges_query: SELECT from_node, to_node, edge_type [, edge_id, properties, weight] FROM ...
nodes_query: optional. SELECT node_id [, node_labels, node_type, properties, vector_embedding] FROM ...
mode: ''append'' (default) or ''replace'': first delete this graph''s relationships and
  memberships, and the nodes then left in no graph (other graphs are untouched).
rebuild_csr: TRUE (default) calls pdb_graph_store_build() at the end.
Returns a JSONB summary: {nodes_loaded, edges_loaded, csr_rebuilt, elapsed_ms, ...}.

This is the recommended write path for derived graphs (relational ETL,
ML extraction pipelines).  Cypher CREATE/MERGE remain available for
ad-hoc edits but are not the optimized path.

Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_graph_bulk_load(text, text, text, text, boolean) FROM PUBLIC;
