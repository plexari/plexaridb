-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- ids.sql -- Identifiers: external node and edge ids, UUIDs, UUIDv7, id generators
-- and the record id strategy.

-- ============================================================================

-- Custom Vertex IDs (UUID/String)

-- External ID mapping for nodes with string/UUID identifiers
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_external_ids (
    id SERIAL PRIMARY KEY,
    external_id TEXT NOT NULL,
    id_type TEXT NOT NULL DEFAULT 'string' CHECK (id_type IN ('string', 'uuid', 'uri')),
    node_id BIGINT NOT NULL,
    namespace TEXT DEFAULT 'default',
    created_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE(external_id, namespace)
);

CREATE INDEX IF NOT EXISTS idx_external_ids_node ON pdb_external_ids(node_id);

-- An external id names a node: the reference rule's triggers
-- (002_core_crud.sql) stand in for the key that pdb_nodes, on the access
-- method, cannot carry.
DROP TRIGGER IF EXISTS pdb_external_ids_node_ref ON pdb_external_ids;
CREATE TRIGGER pdb_external_ids_node_ref
    AFTER INSERT OR UPDATE OF node_id ON pdb_external_ids
    FOR EACH ROW EXECUTE FUNCTION pdb_node_ref_check('node_id', 'pdb_external_ids_node_id_fkey');
DROP TRIGGER IF EXISTS pdb_nodes_ref_external_ids_del ON pdb_nodes;
CREATE TRIGGER pdb_nodes_ref_external_ids_del
    AFTER DELETE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('pdb_external_ids', 'node_id');
DROP TRIGGER IF EXISTS pdb_nodes_ref_external_ids_trunc ON pdb_nodes;
CREATE TRIGGER pdb_nodes_ref_external_ids_trunc
    AFTER TRUNCATE ON pdb_nodes
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_node_ref_action('pdb_external_ids', 'node_id');
CREATE INDEX IF NOT EXISTS idx_external_ids_ns ON pdb_external_ids(namespace, external_id);

CREATE OR REPLACE FUNCTION pdb_set_external_id(
    p_node_id BIGINT,
    p_external_id TEXT,
    p_namespace TEXT DEFAULT 'default',
    p_id_type TEXT DEFAULT 'string'
) RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_id INT;
BEGIN
    INSERT INTO pdb_external_ids (external_id, id_type, node_id, namespace)
    VALUES (p_external_id, p_id_type, p_node_id, p_namespace)
    ON CONFLICT (external_id, namespace)
    DO UPDATE SET node_id = EXCLUDED.node_id, id_type = EXCLUDED.id_type
    RETURNING id INTO v_id;

    RETURN jsonb_build_object('id', v_id, 'external_id', p_external_id, 'node_id', p_node_id);
END;
$$;

CREATE OR REPLACE FUNCTION pdb_list_external_ids(
    p_node_id BIGINT DEFAULT NULL,
    p_namespace TEXT DEFAULT NULL
) RETURNS TABLE(external_id TEXT, id_type TEXT, node_id BIGINT, namespace TEXT)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT eid.external_id, eid.id_type, eid.node_id, eid.namespace
    FROM pdb_external_ids eid
    WHERE (p_node_id IS NULL OR eid.node_id = p_node_id)
      AND (p_namespace IS NULL OR eid.namespace = p_namespace)
    ORDER BY eid.namespace, eid.external_id;
$$;

-- Comments
COMMENT ON FUNCTION pdb_set_external_id(BIGINT, TEXT, TEXT, TEXT) IS
'Map an external string/UUID ID to an internal node_id.

Examples:
  SELECT pdb_set_external_id(1, ''user-abc-123'', ''default'', ''uuid'');
  SELECT pdb_set_external_id(2, ''neo4j:42'', ''neo4j_import'');
';
COMMENT ON FUNCTION pdb_list_external_ids(BIGINT, TEXT) IS 'List external ID mappings.';

-- ============================================================================

-- Custom Edge IDs

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_external_edge_ids (
    id SERIAL PRIMARY KEY,
    external_id TEXT NOT NULL,
    id_type TEXT NOT NULL DEFAULT 'string' CHECK (id_type IN ('string', 'uuid', 'uri')),
    edge_id BIGINT NOT NULL,   -- follows the edge through the topology's delete trigger, not a key
    namespace TEXT DEFAULT 'default',
    created_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE(external_id, namespace)
);

CREATE INDEX IF NOT EXISTS idx_ext_edge_ids_edge ON pdb_external_edge_ids(edge_id);

CREATE OR REPLACE FUNCTION pdb_uuid_to_json(p_uuid TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_uuid UUID;
BEGIN
    v_uuid := p_uuid::UUID;
    RETURN jsonb_build_object(
        'uuid', v_uuid::TEXT,
        'version', (get_byte(decode(replace(p_uuid, '-', ''), 'hex'), 6) >> 4),
        'variant', CASE
            WHEN (get_byte(decode(replace(p_uuid, '-', ''), 'hex'), 8) >> 6) = 2 THEN 'RFC4122'
            WHEN (get_byte(decode(replace(p_uuid, '-', ''), 'hex'), 8) >> 7) = 0 THEN 'NCS'
            ELSE 'other'
        END
    );
END;
$$;

CREATE OR REPLACE FUNCTION pdb_node_uuid(p_node_id BIGINT)
RETURNS TEXT
LANGUAGE sql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT md5('pdb:node:' || p_node_id::TEXT)::UUID::TEXT;
$$;

CREATE OR REPLACE FUNCTION pdb_set_node_uuid(p_node_id BIGINT, p_uuid TEXT DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_uuid TEXT;
BEGIN
    IF p_uuid IS NOT NULL THEN
        PERFORM p_uuid::UUID;  -- validate
        v_uuid := p_uuid;
    ELSE
        v_uuid := gen_random_uuid()::TEXT;
    END IF;
    UPDATE pdb_nodes
    SET properties = COALESCE(properties, '{}'::JSONB) || jsonb_build_object('_uuid', v_uuid)
    WHERE node_id = p_node_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Node % not found', p_node_id;
    END IF;
    RETURN v_uuid;
END;
$$;
COMMENT ON FUNCTION pdb_uuid_to_json(TEXT) IS 'Parse UUID string into JSON with version and variant info.';
COMMENT ON FUNCTION pdb_node_uuid(BIGINT) IS 'Generate deterministic UUID for a node ID.';
COMMENT ON FUNCTION pdb_set_node_uuid(BIGINT, TEXT) IS 'Set or generate UUID property on a node.';

-- ============================================================================

-- UUIDv7 Generation

-- ============================================================================

-- Generate a UUIDv7 (time-ordered UUID)
CREATE OR REPLACE FUNCTION pdb_uuidv7()
RETURNS UUID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_time BIGINT;
    v_bytes BYTEA;
    v_hex TEXT;
BEGIN
    -- Milliseconds since epoch
    v_time := (extract(epoch from clock_timestamp()) * 1000)::bigint;

    -- 6 bytes of timestamp
    v_bytes := decode(lpad(to_hex(v_time), 12, '0'), 'hex');

    -- 10 random bytes
    EXECUTE format('SELECT $1 || %I.gen_random_bytes(10)',
                   _pdb_companion_schema('pgcrypto', 'pdb_uuidv7'))
       INTO v_bytes USING v_bytes;

    -- Set version (0111) and variant (10xx)
    v_hex := encode(v_bytes, 'hex');
    v_hex := substr(v_hex, 1, 12) || '7' || substr(v_hex, 14, 3) ||
             to_hex((x'80'::int | (get_byte(decode(substr(v_hex, 17, 2), 'hex'), 0) & x'3f'::int))) ||
             substr(v_hex, 19);

    RETURN substr(v_hex, 1, 8) || '-' || substr(v_hex, 9, 4) || '-' || substr(v_hex, 13, 4) || '-' ||
           substr(v_hex, 17, 4) || '-' || substr(v_hex, 21, 12);
END;
$$ LANGUAGE plpgsql;

-- Generate a batch of UUIDv7s
CREATE OR REPLACE FUNCTION pdb_uuidv7_batch(
    p_count INTEGER
) RETURNS TABLE(uuid_value UUID) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    FOR i IN 1..p_count LOOP
        uuid_value := pdb_uuidv7();
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_uuidv7() IS 'Generate a time-ordered UUIDv7.';
COMMENT ON FUNCTION pdb_uuidv7_batch(INTEGER) IS 'Generate a batch of UUIDv7s.';

-- ============================================================================

-- Custom ID Generators

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_id_generators (
    generator_name TEXT PRIMARY KEY,
    strategy TEXT NOT NULL DEFAULT 'sequence',  -- sequence, uuid, uuidv7, custom
    prefix TEXT DEFAULT '',
    current_value BIGINT DEFAULT 0,
    step INTEGER DEFAULT 1,
    created_at TIMESTAMPTZ DEFAULT now()
);

CREATE OR REPLACE FUNCTION pdb_id_generator_create(
    p_name TEXT,
    p_strategy TEXT DEFAULT 'sequence',
    p_prefix TEXT DEFAULT '',
    p_start BIGINT DEFAULT 1,
    p_step INTEGER DEFAULT 1
) RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_id_generators(generator_name, strategy, prefix, current_value, step)
    VALUES (p_name, p_strategy, p_prefix, p_start - p_step, p_step)
    ON CONFLICT (generator_name) DO UPDATE
    SET strategy = p_strategy, prefix = p_prefix, current_value = p_start - p_step, step = p_step;
    RETURN p_name;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_id_generate(p_name TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_gen pdb_id_generators%ROWTYPE;
    v_new_val BIGINT;
BEGIN
    UPDATE pdb_id_generators
    SET current_value = current_value + step
    WHERE generator_name = p_name
    RETURNING * INTO v_gen;

    IF v_gen IS NULL THEN
        RAISE EXCEPTION 'ID generator "%" not found', p_name;
    END IF;

    CASE v_gen.strategy
        WHEN 'sequence' THEN
            RETURN v_gen.prefix || v_gen.current_value::text;
        WHEN 'uuid' THEN
            RETURN v_gen.prefix || gen_random_uuid()::text;
        WHEN 'uuidv7' THEN
            RETURN v_gen.prefix || pdb_uuidv7()::text;
        ELSE
            RETURN v_gen.prefix || v_gen.current_value::text;
    END CASE;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_id_generator_info(p_name TEXT)
RETURNS TABLE(generator_name TEXT, strategy TEXT, prefix TEXT, current_value BIGINT, step INTEGER) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT g.generator_name, g.strategy, g.prefix, g.current_value, g.step
    FROM pdb_id_generators g WHERE g.generator_name = p_name;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_id_generator_create(TEXT, TEXT, TEXT, BIGINT, INTEGER) IS 'Create or replace a custom ID generator.';
COMMENT ON FUNCTION pdb_id_generate(TEXT) IS 'Generate next ID from named generator.';
COMMENT ON FUNCTION pdb_id_generator_info(TEXT) IS 'Get info about an ID generator.';

-- ============================================================================

-- UUID Comparison Utilities

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_uuid_valid(p_uuid TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_uuid IS NULL THEN RETURN FALSE; END IF;
    PERFORM p_uuid::uuid;
    RETURN TRUE;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
    RETURN FALSE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;
COMMENT ON FUNCTION pdb_uuid_valid(TEXT) IS 'Validate UUID format.';

-- =============================================================================

-- Configurable Record ID Generation

-- =============================================================================

CREATE TABLE IF NOT EXISTS pdb_id_config (
    graph_name TEXT PRIMARY KEY,
    id_strategy TEXT NOT NULL DEFAULT 'serial' CHECK (id_strategy IN ('serial', 'uuid', 'ulid', 'nanoid', 'custom_sequence')),
    custom_sequence TEXT,
    updated_at TIMESTAMPTZ DEFAULT now()
);

CREATE OR REPLACE FUNCTION pdb_set_id_strategy(p_graph TEXT, p_strategy TEXT, p_sequence TEXT DEFAULT NULL)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_strategy NOT IN ('serial', 'uuid', 'ulid', 'nanoid', 'custom_sequence') THEN
        RAISE EXCEPTION 'Invalid ID strategy: %. Must be serial, uuid, ulid, nanoid, or custom_sequence', p_strategy;
    END IF;
    IF p_strategy = 'custom_sequence' AND p_sequence IS NULL THEN
        RAISE EXCEPTION 'custom_sequence strategy requires a sequence name';
    END IF;
    INSERT INTO pdb_id_config (graph_name, id_strategy, custom_sequence, updated_at)
    VALUES (p_graph, p_strategy, p_sequence, now())
    ON CONFLICT (graph_name) DO UPDATE SET
        id_strategy = EXCLUDED.id_strategy,
        custom_sequence = EXCLUDED.custom_sequence,
        updated_at = now();
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_get_id_strategy(p_graph TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_strategy TEXT;
BEGIN
    SELECT id_strategy INTO v_strategy FROM pdb_id_config WHERE graph_name = p_graph;
    RETURN COALESCE(v_strategy, 'serial');
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_generate_id(p_graph TEXT DEFAULT 'default')
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_config RECORD;
    v_random BYTEA;
BEGIN
    SELECT id_strategy, custom_sequence INTO v_config FROM pdb_id_config WHERE graph_name = p_graph;
    IF NOT FOUND THEN
        RETURN pdb_next_node_id()::text;
    END IF;
    CASE v_config.id_strategy
        WHEN 'serial' THEN RETURN pdb_next_node_id()::text;
        WHEN 'uuid' THEN RETURN gen_random_uuid()::text;
        WHEN 'ulid', 'nanoid' THEN
            -- Random bytes come from pgcrypto, in whichever schema it is
            -- installed: 10 after a ULID's timestamp, 16 for a nanoid.
            EXECUTE format('SELECT %I.gen_random_bytes($1)',
                           _pdb_companion_schema('pgcrypto', 'pdb_generate_id'))
               INTO v_random
              USING CASE v_config.id_strategy WHEN 'ulid' THEN 10 ELSE 16 END;
            IF v_config.id_strategy = 'ulid' THEN
                RETURN lpad(to_hex((extract(epoch FROM clock_timestamp()) * 1000)::bigint), 12, '0') || encode(v_random, 'hex');
            END IF;
            RETURN encode(v_random, 'hex');
        WHEN 'custom_sequence' THEN RETURN nextval(v_config.custom_sequence)::text;
        ELSE RETURN pdb_next_node_id()::text;
    END CASE;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_set_id_strategy(TEXT, TEXT, TEXT) IS 'Set ID generation strategy for a graph.';
COMMENT ON FUNCTION pdb_get_id_strategy(TEXT) IS 'Get current ID strategy for a graph.';
COMMENT ON FUNCTION pdb_generate_id(TEXT) IS 'Generate an ID using the configured strategy.';

-- No single-argument pdb_cypher overload is defined here: it would be
-- ambiguous with the two-argument form, whose second argument has a
-- DEFAULT.

-- ============================================================================
-- Listing functions for the id tables above
-- ============================================================================

-- pdb_id_generators — list all registered ID generators
CREATE OR REPLACE FUNCTION pdb_id_generators()
RETURNS TABLE(generator_name text, strategy text, prefix text,
              current_value bigint, step integer, created_at timestamptz)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT g.generator_name, g.strategy, g.prefix,
           g.current_value, g.step, g.created_at
    FROM pdb_id_generators g ORDER BY g.generator_name;
END;
$$;

-- pdb_external_edge_ids — list external edge ID mappings
CREATE OR REPLACE FUNCTION pdb_external_edge_ids()
RETURNS TABLE(external_id text, id_type text, edge_id bigint,
              namespace text, created_at timestamptz)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT e.external_id, e.id_type, e.edge_id,
           e.namespace, e.created_at
    FROM pdb_external_edge_ids e ORDER BY e.edge_id;
END;
$$;
