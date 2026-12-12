-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- constraints.sql -- Property constraints: immutable properties, user-defined property types,
-- the constraint-violation log, and property-name validation.

-- ============================================================================

-- Constraint Violation Tracking
-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_constraint_violations (
    id BIGSERIAL PRIMARY KEY,
    constraint_name TEXT NOT NULL,
    constraint_type TEXT NOT NULL, -- 'unique', 'existence', 'type', 'range', 'schema'
    entity_type TEXT NOT NULL,     -- 'node' or 'edge'
    entity_id BIGINT,
    violation_detail TEXT NOT NULL,
    detected_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_pdb_cv_constraint ON pdb_constraint_violations(constraint_name);
CREATE INDEX IF NOT EXISTS idx_pdb_cv_detected ON pdb_constraint_violations(detected_at);

CREATE OR REPLACE FUNCTION pdb_check_unique_violations(
    p_property_key TEXT,
    p_label TEXT DEFAULT NULL
)
RETURNS TABLE(violation_count BIGINT, violations JSONB)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_where TEXT := 'properties ? ' || quote_literal(p_property_key);
    v_count BIGINT;
    v_violations JSONB;
    v_cname TEXT;
BEGIN
    IF p_label IS NOT NULL THEN
        v_where := v_where || format(' AND %L = ANY(node_labels)', p_label);
    END IF;

    v_cname := 'unique_' || COALESCE(p_label, 'all') || '_' || p_property_key;

    EXECUTE format(
        'SELECT count(*), COALESCE(jsonb_agg(jsonb_build_object(
            ''value'', val, ''count'', cnt, ''node_ids'', ids
        )), ''[]''::jsonb)
        FROM (
            SELECT properties->>%L AS val, count(*) AS cnt, jsonb_agg(node_id) AS ids
            FROM pdb_nodes WHERE %s
            GROUP BY properties->>%L
            HAVING count(*) > 1
        ) t',
        p_property_key, v_where, p_property_key
    ) INTO v_count, v_violations;

    -- Log violations
    IF v_count > 0 THEN
        INSERT INTO pdb_constraint_violations (constraint_name, constraint_type, entity_type, violation_detail)
        VALUES (v_cname, 'unique', 'node', format('%s duplicate values for %s', v_count, p_property_key));
    END IF;

    violation_count := v_count;
    violations := v_violations;
    RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_check_existence_violations(
    p_property_key TEXT,
    p_label TEXT DEFAULT NULL
)
RETURNS TABLE(violation_count BIGINT, node_ids JSONB)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_where TEXT := format('NOT (properties ? %L)', p_property_key);
    v_count BIGINT;
    v_ids JSONB;
    v_cname TEXT;
BEGIN
    IF p_label IS NOT NULL THEN
        v_where := v_where || format(' AND %L = ANY(node_labels)', p_label);
    END IF;

    v_cname := 'existence_' || COALESCE(p_label, 'all') || '_' || p_property_key;

    EXECUTE format(
        'SELECT count(*), COALESCE(jsonb_agg(node_id), ''[]''::jsonb) FROM pdb_nodes WHERE %s',
        v_where
    ) INTO v_count, v_ids;

    IF v_count > 0 THEN
        INSERT INTO pdb_constraint_violations (constraint_name, constraint_type, entity_type, violation_detail)
        VALUES (v_cname, 'existence', 'node', format('%s nodes missing property %s', v_count, p_property_key));
    END IF;

    violation_count := v_count;
    node_ids := v_ids;
    RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_violation_stats()
RETURNS TABLE(constraint_name TEXT, constraint_type TEXT, total_violations BIGINT, last_detected TIMESTAMPTZ)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT cv.constraint_name, cv.constraint_type, count(*) AS total_violations,
           max(cv.detected_at) AS last_detected
    FROM pdb_constraint_violations cv
    GROUP BY cv.constraint_name, cv.constraint_type
    ORDER BY count(*) DESC;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_clear_violations(
    p_constraint_name TEXT DEFAULT NULL
)
RETURNS BIGINT
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    IF p_constraint_name IS NOT NULL THEN
        WITH d AS (DELETE FROM pdb_constraint_violations WHERE constraint_name = p_constraint_name RETURNING 1)
        SELECT count(*) INTO v_count FROM d;
    ELSE
        WITH d AS (DELETE FROM pdb_constraint_violations RETURNING 1)
        SELECT count(*) INTO v_count FROM d;
    END IF;
    RETURN v_count;
END;
$$;

COMMENT ON FUNCTION pdb_check_unique_violations(TEXT, TEXT) IS
'Check for duplicate property values across nodes. Logs violations and returns details.';
COMMENT ON FUNCTION pdb_check_existence_violations(TEXT, TEXT) IS
'Check for missing required properties on nodes. Logs violations and returns node IDs.';
COMMENT ON FUNCTION pdb_violation_stats() IS
'Summary of all constraint violations grouped by constraint.';
COMMENT ON FUNCTION pdb_clear_violations(TEXT) IS
'Clear violation records. Pass constraint name to clear specific, or NULL to clear all.';

-- =============================================================================

-- Immutable property constraint

-- =============================================================================

CREATE TABLE IF NOT EXISTS pdb_immutable_properties (
    id SERIAL PRIMARY KEY,
    entity_type TEXT NOT NULL CHECK (entity_type IN ('node', 'edge')),
    label_or_type TEXT,  -- NULL = all nodes/edges
    property_key TEXT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE(entity_type, label_or_type, property_key)
);

CREATE OR REPLACE FUNCTION pdb_add_immutable_constraint(
    p_entity_type TEXT,
    p_label_or_type TEXT,
    p_property_key TEXT
)
RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_immutable_properties (entity_type, label_or_type, property_key)
    VALUES (p_entity_type, p_label_or_type, p_property_key)
    ON CONFLICT (entity_type, label_or_type, property_key) DO NOTHING;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_list_immutable_constraints(
    p_entity_type TEXT DEFAULT NULL
)
RETURNS TABLE(entity_type TEXT, label_or_type TEXT, property_key TEXT, created_at TIMESTAMPTZ)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT ip.entity_type, ip.label_or_type, ip.property_key, ip.created_at
    FROM pdb_immutable_properties ip
    WHERE (p_entity_type IS NULL OR ip.entity_type = p_entity_type)
    ORDER BY ip.entity_type, ip.label_or_type, ip.property_key;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_check_immutable_node()
RETURNS TRIGGER
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_type TEXT;
    v_prop TEXT;
    v_old_val JSONB;
    v_new_val JSONB;
BEGIN
    IF TG_OP != 'UPDATE' THEN RETURN NEW; END IF;

    v_type := NEW.node_type;

    FOR v_prop IN
        SELECT ip.property_key FROM pdb_immutable_properties ip
        WHERE ip.entity_type = 'node'
          AND (ip.label_or_type IS NULL OR ip.label_or_type = v_type)
    LOOP
        v_old_val := OLD.properties -> v_prop;
        v_new_val := NEW.properties -> v_prop;
        IF v_old_val IS NOT NULL AND v_old_val IS DISTINCT FROM v_new_val THEN
            RAISE EXCEPTION 'Cannot modify immutable property "%" on node %', v_prop, NEW.node_id;
        END IF;
    END LOOP;

    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_check_immutable_edge()
RETURNS TRIGGER
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_type TEXT;
    v_prop TEXT;
    v_old_val JSONB;
    v_new_val JSONB;
BEGIN
    IF TG_OP != 'UPDATE' THEN RETURN NEW; END IF;

    v_type := _pdb_edge_type_name_of(NEW.edge_id);

    FOR v_prop IN
        SELECT ip.property_key FROM pdb_immutable_properties ip
        WHERE ip.entity_type = 'edge'
          AND (ip.label_or_type IS NULL OR ip.label_or_type = v_type)
    LOOP
        v_old_val := OLD.properties -> v_prop;
        v_new_val := NEW.properties -> v_prop;
        IF v_old_val IS NOT NULL AND v_old_val IS DISTINCT FROM v_new_val THEN
            RAISE EXCEPTION 'Cannot modify immutable property "%" on edge %', v_prop, NEW.edge_id;
        END IF;
    END LOOP;

    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_enable_immutable_checks()
RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_pdb_immutable_node') THEN
        EXECUTE 'CREATE TRIGGER trg_pdb_immutable_node BEFORE UPDATE ON pdb_nodes FOR EACH ROW EXECUTE FUNCTION pdb_check_immutable_node()';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_pdb_immutable_edge') THEN
        EXECUTE 'CREATE TRIGGER trg_pdb_immutable_edge BEFORE UPDATE ON pdb_edge_payload FOR EACH ROW EXECUTE FUNCTION pdb_check_immutable_edge()';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_disable_immutable_checks()
RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    EXECUTE 'DROP TRIGGER IF EXISTS trg_pdb_immutable_node ON pdb_nodes';
    EXECUTE 'DROP TRIGGER IF EXISTS trg_pdb_immutable_edge ON pdb_edge_payload';
END;
$$;

COMMENT ON FUNCTION pdb_add_immutable_constraint(TEXT, TEXT, TEXT) IS
'Mark a property as immutable. entity_type=node|edge, label_or_type=specific or NULL for all.';
COMMENT ON FUNCTION pdb_list_immutable_constraints(TEXT) IS
'List all immutable property constraints. Filter by entity_type.';
COMMENT ON FUNCTION pdb_enable_immutable_checks() IS
'Enable immutable property enforcement via triggers on pdb_nodes/pdb_edges.';
COMMENT ON FUNCTION pdb_disable_immutable_checks() IS
'Disable immutable property triggers.';

-- ============================================================================

-- User-Defined Types (Property Schemas)

-- ============================================================================

-- Table for type definitions
CREATE TABLE IF NOT EXISTS pdb_type_definitions (
    type_name TEXT PRIMARY KEY,
    schema_def JSONB NOT NULL,
    created_at TIMESTAMPTZ DEFAULT now(),
    description TEXT
);

-- Define a type schema
CREATE OR REPLACE FUNCTION pdb_type_define(
    p_type_name TEXT,
    p_schema JSONB,
    p_description TEXT DEFAULT NULL
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_json_require(p_schema, 'object', 'p_schema');
    INSERT INTO pdb_type_definitions(type_name, schema_def, description)
    VALUES (p_type_name, p_schema, p_description)
    ON CONFLICT (type_name) DO UPDATE SET schema_def = EXCLUDED.schema_def, description = EXCLUDED.description;
    RETURN TRUE;
END;
$$ LANGUAGE plpgsql;

-- Validate node properties against a type schema
CREATE OR REPLACE FUNCTION pdb_type_validate(
    p_node_id BIGINT,
    p_type_name TEXT
) RETURNS TABLE(is_valid BOOLEAN, violations TEXT[]) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_schema JSONB;
    v_props JSONB;
    v_violations TEXT[] := '{}';
    v_field RECORD;
BEGIN
    SELECT schema_def INTO v_schema FROM pdb_type_definitions WHERE type_name = p_type_name;
    IF v_schema IS NULL THEN
        is_valid := FALSE;
        violations := ARRAY['Type not found: ' || p_type_name];
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT properties INTO v_props FROM pdb_nodes WHERE node_id = p_node_id;
    IF v_props IS NULL THEN
        is_valid := FALSE;
        violations := ARRAY['Node not found: ' || p_node_id];
        RETURN NEXT;
        RETURN;
    END IF;

    -- Check required fields and types
    FOR v_field IN SELECT key, value FROM jsonb_each(v_schema)
    LOOP
        IF v_field.value->>'required' = 'true' AND v_props->>v_field.key IS NULL THEN
            v_violations := array_append(v_violations, 'Missing required field: ' || v_field.key);
        ELSIF v_props->>v_field.key IS NOT NULL AND v_field.value->>'type' IS NOT NULL THEN
            CASE v_field.value->>'type'
            WHEN 'number' THEN
                BEGIN
                    PERFORM (v_props->>v_field.key)::double precision;
                EXCEPTION
                    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                    WHEN OTHERS THEN
                    v_violations := array_append(v_violations, 'Type mismatch for ' || v_field.key || ': expected number');
                END;
            WHEN 'integer' THEN
                BEGIN
                    PERFORM (v_props->>v_field.key)::bigint;
                EXCEPTION
                    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                    WHEN OTHERS THEN
                    v_violations := array_append(v_violations, 'Type mismatch for ' || v_field.key || ': expected integer');
                END;
            WHEN 'boolean' THEN
                IF v_props->>v_field.key NOT IN ('true', 'false') THEN
                    v_violations := array_append(v_violations, 'Type mismatch for ' || v_field.key || ': expected boolean');
                END IF;
            ELSE
                NULL; -- string or unknown type, accept anything
            END CASE;
        END IF;
    END LOOP;

    is_valid := array_length(v_violations, 1) IS NULL;
    violations := v_violations;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

-- List defined types
CREATE OR REPLACE FUNCTION pdb_type_list()
RETURNS TABLE(type_name TEXT, field_count BIGINT, description TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT t.type_name,
           (SELECT count(*) FROM jsonb_each(t.schema_def))::bigint AS field_count,
           t.description
    FROM pdb_type_definitions t
    ORDER BY t.type_name;
END;
$$ LANGUAGE plpgsql;

-- Drop a type definition
CREATE OR REPLACE FUNCTION pdb_type_drop(
    p_type_name TEXT
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM pdb_type_definitions WHERE type_name = p_type_name;
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_type_define(TEXT, JSONB, TEXT) IS 'Define a property type schema.';
COMMENT ON FUNCTION pdb_type_validate(BIGINT, TEXT) IS 'Validate node properties against a type schema.';
COMMENT ON FUNCTION pdb_type_list() IS 'List all defined type schemas.';
COMMENT ON FUNCTION pdb_type_drop(TEXT) IS 'Drop a type definition.';

-- ============================================================================

-- Reserved Word Safety / Property Name Validation

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_is_reserved_word(p_word TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_reserved TEXT[] := ARRAY[
        'select', 'from', 'where', 'insert', 'update', 'delete', 'create', 'drop',
        'alter', 'table', 'index', 'view', 'function', 'trigger', 'grant', 'revoke',
        'match', 'return', 'with', 'order', 'by', 'limit', 'skip', 'union',
        'node', 'edge', 'vertex', 'path', 'graph', 'cypher',
        'true', 'false', 'null', 'and', 'or', 'not', 'in', 'is', 'as',
        'case', 'when', 'then', 'else', 'end', 'exists', 'between', 'like',
        'type', 'label', 'labels', 'id', 'properties', 'tags'
    ];
BEGIN
    RETURN lower(trim(p_word)) = ANY(v_reserved);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_validate_property_name(p_name TEXT)
RETURNS TABLE(valid BOOLEAN, issue TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_name IS NULL OR length(trim(p_name)) = 0 THEN
        valid := FALSE; issue := 'Empty property name'; RETURN NEXT; RETURN;
    END IF;
    IF p_name ~ '^[0-9]' THEN
        valid := FALSE; issue := 'Starts with digit'; RETURN NEXT; RETURN;
    END IF;
    IF p_name ~ '[^a-zA-Z0-9_]' THEN
        valid := FALSE; issue := 'Contains special characters'; RETURN NEXT; RETURN;
    END IF;
    IF pdb_is_reserved_word(p_name) THEN
        valid := FALSE; issue := 'Reserved word: ' || p_name; RETURN NEXT; RETURN;
    END IF;
    valid := TRUE; issue := ''; RETURN NEXT;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_safe_property_name(p_name TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF pdb_is_reserved_word(p_name) THEN
        RETURN '_' || p_name;
    END IF;
    RETURN regexp_replace(p_name, '[^a-zA-Z0-9_]', '_', 'g');
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_is_reserved_word(TEXT) IS 'Check if a word is a SQL/Cypher reserved word.';
COMMENT ON FUNCTION pdb_validate_property_name(TEXT) IS 'Validate a property name for safety.';
COMMENT ON FUNCTION pdb_safe_property_name(TEXT) IS 'Sanitize a property name to be safe.';

-- pdb_type_definitions — list registered type schemas
CREATE OR REPLACE FUNCTION pdb_type_definitions()
RETURNS TABLE(type_name text, schema_def jsonb,
              description text, created_at timestamptz)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT t.type_name, t.schema_def, t.description, t.created_at
    FROM pdb_type_definitions t ORDER BY t.type_name;
END;
$$;
