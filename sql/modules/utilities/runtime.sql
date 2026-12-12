-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- runtime.sql -- Session and runtime state: error codes, the cache table, graph variables,
-- the query-context stack, change notifications, user-defined functions,
-- bulk statement execution, configuration checks and the C-backed state readers.

-- ============================================================================

-- Function Stack Traces (Query Context Tracking)

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_query_context (
    session_id TEXT NOT NULL DEFAULT pg_backend_pid()::TEXT,
    depth INT NOT NULL DEFAULT 0,
    function_name TEXT NOT NULL,
    query_text TEXT,
    started_at TIMESTAMPTZ DEFAULT clock_timestamp(),
    metadata JSONB DEFAULT '{}'::JSONB
);

CREATE INDEX IF NOT EXISTS idx_pdb_query_context_session ON pdb_query_context(session_id);

CREATE OR REPLACE FUNCTION pdb_push_context(p_function TEXT, p_query TEXT DEFAULT NULL, p_metadata JSONB DEFAULT NULL, p_session_id TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_depth INT;
    v_sid TEXT := COALESCE(p_session_id, pg_backend_pid()::TEXT);
BEGIN
    PERFORM pdb_json_require(p_metadata, 'object', 'p_metadata');
    SELECT COALESCE(MAX(depth), -1) + 1 INTO v_depth
    FROM pdb_query_context WHERE session_id = v_sid;

    INSERT INTO pdb_query_context(session_id, depth, function_name, query_text, metadata)
    VALUES (v_sid, v_depth, p_function, p_query, COALESCE(p_metadata, '{}'::JSONB));

    RETURN jsonb_build_object('depth', v_depth, 'function', p_function);
END;
$$;

CREATE OR REPLACE FUNCTION pdb_pop_context(p_session_id TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_sid TEXT := COALESCE(p_session_id, pg_backend_pid()::TEXT);
    v_row RECORD;
BEGIN
    SELECT * INTO v_row FROM pdb_query_context
    WHERE session_id = v_sid ORDER BY depth DESC LIMIT 1;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('error', 'no context to pop');
    END IF;

    DELETE FROM pdb_query_context
    WHERE session_id = v_sid AND depth = v_row.depth;

    RETURN jsonb_build_object('popped', v_row.function_name, 'depth', v_row.depth);
END;
$$;

COMMENT ON FUNCTION pdb_push_context(TEXT, TEXT, JSONB, TEXT) IS
'Push a function onto the query execution context stack for debugging.
Returns JSONB with depth and function name.

Examples:
  SELECT pdb_push_context(''my_function'', ''MATCH (n) RETURN n'');
';

-- ============================================================================

-- Change Notifications with Before/After Comparison

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_change_notifications (
    id BIGSERIAL PRIMARY KEY,
    table_name TEXT NOT NULL,
    entity_id BIGINT NOT NULL,
    operation TEXT NOT NULL CHECK (operation IN ('INSERT', 'UPDATE', 'DELETE')),
    old_properties JSONB,
    new_properties JSONB,
    changed_fields TEXT[],
    changed_at TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_change_notif_entity ON pdb_change_notifications(table_name, entity_id);
CREATE INDEX IF NOT EXISTS idx_change_notif_time ON pdb_change_notifications(changed_at);

-- Separate trigger functions for nodes and edges to avoid cross-table column references
CREATE OR REPLACE FUNCTION pdb_change_notify_nodes_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_changed TEXT[];
    v_key TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO pdb_change_notifications (table_name, entity_id, operation, new_properties, changed_fields)
        VALUES (TG_TABLE_NAME, NEW.node_id, 'INSERT', NEW.properties,
                ARRAY(SELECT jsonb_object_keys(NEW.properties)));
        RETURN NEW;
    ELSIF TG_OP = 'UPDATE' THEN
        v_changed := ARRAY[]::TEXT[];
        FOR v_key IN SELECT jsonb_object_keys(NEW.properties) UNION SELECT jsonb_object_keys(OLD.properties)
        LOOP
            IF (NEW.properties->v_key) IS DISTINCT FROM (OLD.properties->v_key) THEN
                v_changed := v_changed || v_key;
            END IF;
        END LOOP;
        IF array_length(v_changed, 1) > 0 THEN
            INSERT INTO pdb_change_notifications (table_name, entity_id, operation, old_properties, new_properties, changed_fields)
            VALUES (TG_TABLE_NAME, NEW.node_id, 'UPDATE', OLD.properties, NEW.properties, v_changed);
        END IF;
        RETURN NEW;
    ELSIF TG_OP = 'DELETE' THEN
        INSERT INTO pdb_change_notifications (table_name, entity_id, operation, old_properties, changed_fields)
        VALUES (TG_TABLE_NAME, OLD.node_id, 'DELETE', OLD.properties,
                ARRAY(SELECT jsonb_object_keys(OLD.properties)));
        RETURN OLD;
    END IF;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_change_notify_edges_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_changed TEXT[];
    v_key TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO pdb_change_notifications (table_name, entity_id, operation, new_properties, changed_fields)
        VALUES (TG_TABLE_NAME, NEW.edge_id, 'INSERT', NEW.properties,
                ARRAY(SELECT jsonb_object_keys(NEW.properties)));
        RETURN NEW;
    ELSIF TG_OP = 'UPDATE' THEN
        v_changed := ARRAY[]::TEXT[];
        FOR v_key IN SELECT jsonb_object_keys(NEW.properties) UNION SELECT jsonb_object_keys(OLD.properties)
        LOOP
            IF (NEW.properties->v_key) IS DISTINCT FROM (OLD.properties->v_key) THEN
                v_changed := v_changed || v_key;
            END IF;
        END LOOP;
        IF array_length(v_changed, 1) > 0 THEN
            INSERT INTO pdb_change_notifications (table_name, entity_id, operation, old_properties, new_properties, changed_fields)
            VALUES (TG_TABLE_NAME, NEW.edge_id, 'UPDATE', OLD.properties, NEW.properties, v_changed);
        END IF;
        RETURN NEW;
    ELSIF TG_OP = 'DELETE' THEN
        INSERT INTO pdb_change_notifications (table_name, entity_id, operation, old_properties, changed_fields)
        VALUES (TG_TABLE_NAME, OLD.edge_id, 'DELETE', OLD.properties,
                ARRAY(SELECT jsonb_object_keys(OLD.properties)));
        RETURN OLD;
    END IF;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_enable_change_notifications(p_table TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_trigger_name TEXT;
    v_func_name TEXT;
BEGIN
    v_trigger_name := 'trg_change_notify_' || p_table;

    -- Select the right trigger function based on table
    IF p_table = 'pdb_nodes' THEN
        v_func_name := 'pdb_change_notify_nodes_trigger';
    ELSIF p_table = 'pdb_edges' THEN
        v_func_name := 'pdb_change_notify_edges_trigger';
    ELSE
        RAISE EXCEPTION 'Change notifications only supported for pdb_nodes and pdb_edges, got: %', p_table;
    END IF;

    EXECUTE format('DROP TRIGGER IF EXISTS %I ON %I', v_trigger_name, p_table);
    EXECUTE format(
        'CREATE TRIGGER %I AFTER INSERT OR UPDATE OR DELETE ON %I
         FOR EACH ROW EXECUTE FUNCTION %I()',
        v_trigger_name, p_table, v_func_name
    );
    RETURN jsonb_build_object('table', p_table, 'trigger', v_trigger_name, 'status', 'enabled');
END;
$$;

CREATE OR REPLACE FUNCTION pdb_disable_change_notifications(p_table TEXT)
RETURNS JSONB
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON %I', 'trg_change_notify_' || p_table, p_table);
    RETURN jsonb_build_object('table', p_table, 'status', 'disabled');
END;
$$;

-- Comments
COMMENT ON FUNCTION pdb_enable_change_notifications(TEXT) IS 'Enable CDC-style change notifications on a table.';
COMMENT ON FUNCTION pdb_disable_change_notifications(TEXT) IS 'Disable change notifications on a table.';

-- ============================================================================

-- Standardized Error Codes

-- ============================================================================

-- Error code lookup table
CREATE TABLE IF NOT EXISTS pdb_error_codes (
    code TEXT PRIMARY KEY,
    message TEXT NOT NULL,
    category TEXT NOT NULL DEFAULT 'general',
    http_status INTEGER DEFAULT 500,
    is_default BOOLEAN NOT NULL DEFAULT false
);

-- The built-in codes are marked is_default, and pg_dump writes the others
-- (_pdb_default_row_gives_way, in the core utilities, says how).
CREATE OR REPLACE TRIGGER pdb_error_codes_default_gives_way
    BEFORE INSERT ON pdb_error_codes
    FOR EACH ROW EXECUTE FUNCTION _pdb_default_row_gives_way('code');
CREATE OR REPLACE TRIGGER pdb_error_codes_default_changed
    BEFORE UPDATE ON pdb_error_codes
    FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*)
    EXECUTE FUNCTION _pdb_default_row_gives_way('code');

-- Populate standard error codes
INSERT INTO pdb_error_codes(code, message, category, http_status, is_default)
SELECT v.code, v.message, v.category, v.http_status, true FROM (VALUES
    ('QE001', 'Node not found', 'node', 404),
    ('QE002', 'Edge not found', 'edge', 404),
    ('QE003', 'Node type required', 'validation', 400),
    ('QE004', 'Edge type required', 'validation', 400),
    ('QE005', 'Invalid node ID', 'validation', 400),
    ('QE006', 'Invalid edge ID', 'validation', 400),
    ('QE007', 'Duplicate node', 'constraint', 409),
    ('QE008', 'Duplicate edge', 'constraint', 409),
    ('QE009', 'Foreign key violation', 'constraint', 409),
    ('QE010', 'Property type mismatch', 'validation', 400),
    ('QE011', 'Immutable property violation', 'constraint', 403),
    ('QE012', 'Schema validation failed', 'constraint', 400),
    ('QE013', 'Cypher syntax error', 'query', 400),
    ('QE014', 'Query timeout', 'query', 408),
    ('QE015', 'Query cancelled', 'query', 499),
    ('QE016', 'Graph not found', 'graph', 404),
    ('QE017', 'Permission denied', 'auth', 403),
    ('QE018', 'Authentication failed', 'auth', 401),
    ('QE019', 'Rate limit exceeded', 'throttle', 429),
    ('QE020', 'Internal error', 'internal', 500)
) AS v(code, message, category, http_status)
ON CONFLICT (code) DO NOTHING;

-- Look up an error code
CREATE OR REPLACE FUNCTION pdb_error(p_code TEXT)
RETURNS TABLE(code TEXT, message TEXT, category TEXT, http_status INTEGER) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT e.code, e.message, e.category, e.http_status
    FROM pdb_error_codes e WHERE e.code = p_code;
$$ LANGUAGE sql STABLE;

-- Raise an error with a standardized code
CREATE OR REPLACE FUNCTION pdb_raise_error(p_code TEXT, p_detail TEXT DEFAULT NULL)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_msg TEXT;
BEGIN
    SELECT message INTO v_msg FROM pdb_error_codes WHERE code = p_code;
    IF v_msg IS NULL THEN
        v_msg := 'Unknown error';
    END IF;
    RAISE EXCEPTION '%: % %', p_code, v_msg, COALESCE('- ' || p_detail, '')
        USING ERRCODE = 'raise_exception';
END;
$$ LANGUAGE plpgsql;

-- List all error codes
CREATE OR REPLACE FUNCTION pdb_list_error_codes(p_category TEXT DEFAULT NULL)
RETURNS TABLE(code TEXT, message TEXT, category TEXT, http_status INTEGER) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT e.code, e.message, e.category, e.http_status
    FROM pdb_error_codes e
    WHERE (p_category IS NULL OR e.category = p_category)
    ORDER BY e.code;
$$ LANGUAGE sql STABLE;

-- Add custom error code
CREATE OR REPLACE FUNCTION pdb_add_error_code(
    p_code TEXT, p_message TEXT, p_category TEXT DEFAULT 'custom', p_http_status INTEGER DEFAULT 500
) RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_error_codes(code, message, category, http_status)
    VALUES (p_code, p_message, p_category, p_http_status)
    ON CONFLICT (code) DO UPDATE SET message = p_message, category = p_category, http_status = p_http_status;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_error(TEXT) IS 'Look up a standardized error code.';
COMMENT ON FUNCTION pdb_raise_error(TEXT, TEXT) IS 'Raise an exception with a standardized error code.';
COMMENT ON FUNCTION pdb_list_error_codes(TEXT) IS 'List all error codes, optionally filtered by category.';
COMMENT ON FUNCTION pdb_add_error_code(TEXT, TEXT, TEXT, INTEGER) IS 'Register a custom error code.';

-- ============================================================================

-- Cache Invalidation / Management API

-- ============================================================================

-- Cache metadata table
CREATE TABLE IF NOT EXISTS pdb_cache_entries (
    cache_key TEXT PRIMARY KEY,
    cache_value JSONB NOT NULL,
    created_at TIMESTAMPTZ DEFAULT now(),
    expires_at TIMESTAMPTZ DEFAULT NULL,
    tags TEXT[] DEFAULT ARRAY[]::TEXT[]
);

-- Set a cache entry
CREATE OR REPLACE FUNCTION pdb_cache_set(
    p_key TEXT,
    p_value JSONB,
    p_ttl_seconds INTEGER DEFAULT NULL,
    p_tags TEXT[] DEFAULT ARRAY[]::TEXT[]
) RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_cache_entries(cache_key, cache_value, expires_at, tags)
    VALUES (p_key, p_value,
            CASE WHEN p_ttl_seconds IS NOT NULL THEN now() + (p_ttl_seconds || ' seconds')::INTERVAL ELSE NULL END,
            p_tags)
    ON CONFLICT (cache_key) DO UPDATE
    SET cache_value = p_value,
        created_at = now(),
        expires_at = CASE WHEN p_ttl_seconds IS NOT NULL THEN now() + (p_ttl_seconds || ' seconds')::INTERVAL ELSE NULL END,
        tags = p_tags;
END;
$$ LANGUAGE plpgsql;

-- Get a cache entry (returns NULL if expired)
CREATE OR REPLACE FUNCTION pdb_cache_get(p_key TEXT) RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_val JSONB;
BEGIN
    SELECT cache_value INTO v_val FROM pdb_cache_entries
    WHERE cache_key = p_key AND (expires_at IS NULL OR expires_at > now());
    RETURN v_val;
END;
$$ LANGUAGE plpgsql STABLE;

-- Clear entire cache
CREATE OR REPLACE FUNCTION pdb_cache_clear() RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_count BIGINT;
BEGIN
    DELETE FROM pdb_cache_entries;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_cache_set(TEXT, JSONB, INTEGER, TEXT[]) IS 'Set a cache entry with optional TTL and tags.';
COMMENT ON FUNCTION pdb_cache_get(TEXT) IS 'Get a cache entry (NULL if expired or missing).';
COMMENT ON FUNCTION pdb_cache_clear() IS 'Clear entire cache.';

-- ============================================================================

-- Graph-Level Variables

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_graph_variables (
    var_key TEXT PRIMARY KEY,
    var_value JSONB NOT NULL,
    updated_at TIMESTAMPTZ DEFAULT now()
);

CREATE OR REPLACE FUNCTION pdb_graph_var_set(p_key TEXT, p_value JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pdb_graph_variables(var_key, var_value, updated_at)
    VALUES (p_key, p_value, now())
    ON CONFLICT (var_key) DO UPDATE SET var_value = p_value, updated_at = now();
    RETURN p_value;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_graph_var_get(p_key TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_val JSONB;
BEGIN
    SELECT var_value INTO v_val FROM pdb_graph_variables WHERE var_key = p_key;
    RETURN v_val;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_graph_var_delete(p_key TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM pdb_graph_variables WHERE var_key = p_key;
    RETURN FOUND;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_graph_var_exists(p_key TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN EXISTS(SELECT 1 FROM pdb_graph_variables WHERE var_key = p_key);
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_graph_var_set(TEXT, JSONB) IS 'Set a graph-level variable.';
COMMENT ON FUNCTION pdb_graph_var_get(TEXT) IS 'Get a graph-level variable value.';
COMMENT ON FUNCTION pdb_graph_var_delete(TEXT) IS 'Delete a graph-level variable.';
COMMENT ON FUNCTION pdb_graph_var_exists(TEXT) IS 'Check if a graph-level variable exists.';

-- ============================================================================

-- Configuration Validation

-- ============================================================================

-- Both functions read pg_settings, the engine's own definitions, rather than
-- a hand-kept list of names, which would drift from the settings the code
-- defines.
CREATE OR REPLACE FUNCTION pdb_validate_config(p_param TEXT, p_value TEXT)
RETURNS TABLE(valid BOOLEAN, message TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_setting RECORD;
    v_num NUMERIC;
BEGIN
    SELECT s.vartype, s.unit, s.min_val, s.max_val, s.enumvals INTO v_setting
    FROM pg_catalog.pg_settings s
    WHERE s.name = p_param AND s.name LIKE 'plexaridb.%';
    IF NOT FOUND THEN
        valid := false;
        message := 'Unknown parameter: ' || p_param;
        RETURN NEXT;
        RETURN;
    END IF;

    IF v_setting.vartype IN ('integer', 'real') THEN
        BEGIN
            v_num := p_value::numeric;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            valid := false;
            message := p_param || ' must be a number'
                || COALESCE(' (in ' || v_setting.unit || ')', '') || ', got: ' || p_value;
            RETURN NEXT;
            RETURN;
        END;
        IF v_setting.vartype = 'integer' AND v_num <> trunc(v_num) THEN
            valid := false;
            message := p_param || ' must be an integer, got: ' || p_value;
            RETURN NEXT;
            RETURN;
        END IF;
        IF v_num < v_setting.min_val::numeric THEN
            valid := false;
            message := p_param || ' must be >= ' || v_setting.min_val;
            RETURN NEXT;
            RETURN;
        END IF;
        IF v_num > v_setting.max_val::numeric THEN
            valid := false;
            message := p_param || ' must be <= ' || v_setting.max_val;
            RETURN NEXT;
            RETURN;
        END IF;
    ELSIF v_setting.vartype = 'bool' THEN
        IF lower(p_value) NOT IN ('true', 'false', 'on', 'off', 'yes', 'no', '1', '0') THEN
            valid := false;
            message := p_param || ' must be a boolean value';
            RETURN NEXT;
            RETURN;
        END IF;
    ELSIF v_setting.vartype = 'enum' THEN
        IF NOT (p_value = ANY (v_setting.enumvals)) THEN
            valid := false;
            message := p_param || ' must be one of: ' || array_to_string(v_setting.enumvals, ', ');
            RETURN NEXT;
            RETURN;
        END IF;
    END IF;

    valid := true;
    message := 'OK';
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_config_list()
RETURNS TABLE(param_name TEXT, param_type TEXT, default_value TEXT, description TEXT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    SELECT s.name, s.vartype, s.boot_val, s.short_desc
    FROM pg_catalog.pg_settings s
    WHERE s.name LIKE 'plexaridb.%'
    ORDER BY s.name;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_validate_config(TEXT, TEXT) IS 'Validate a value for a plexaridb setting against its definition (type, bounds, allowed values).';
COMMENT ON FUNCTION pdb_config_list() IS 'List every plexaridb setting with its type, default and description.';

-- =============================================================================

-- User-Defined Functions in Query Language (DEF blocks)

-- =============================================================================

CREATE TABLE IF NOT EXISTS pdb_user_functions (
    func_name TEXT PRIMARY KEY,
    param_names TEXT[] NOT NULL DEFAULT '{}',
    body TEXT NOT NULL,
    return_type TEXT DEFAULT 'TEXT',
    description TEXT,
    created_by TEXT DEFAULT current_user,
    created_at TIMESTAMPTZ DEFAULT now()
);

CREATE OR REPLACE FUNCTION pdb_define_function(p_name TEXT, p_params TEXT[], p_body TEXT, p_return_type TEXT DEFAULT 'TEXT', p_desc TEXT DEFAULT NULL)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_param_list TEXT := '';
    v_param TEXT;
    v_idx INTEGER := 1;
    v_sql TEXT;
BEGIN
    -- Restrict name + param identifiers to safe characters.  The function is
    -- caller-privilege (not SECURITY DEFINER) so the caller could otherwise
    -- CREATE FUNCTION directly; validation still guards against surprising
    -- second-order injection at drop time (pdb_drop_function reads the name
    -- back from pdb_user_functions and re-formats it into SQL).
    IF p_name IS NULL OR p_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'invalid function name: %', p_name;
    END IF;
    -- Return type: identifier + optional typmod parens + optional []
    -- suffix.  Crucially NO spaces — a pattern that allowed them would
    -- let "TEXT SECURITY DEFINER" through verbatim, and the trailing
    -- modifier would attach to the CREATE FUNCTION as a security clause,
    -- planting a SECURITY DEFINER function callable by other sessions.
    -- Disallow `.` here too (no schema-qualified return types — relax if
    -- a real workload needs them).
    IF p_return_type IS NULL OR p_return_type !~ '^[a-zA-Z_][a-zA-Z0-9_]*(\([0-9]+(,[0-9]+)?\))?(\[\])?$' THEN
        RAISE EXCEPTION 'invalid return type: %', p_return_type;
    END IF;
    -- Build parameter list
    FOREACH v_param IN ARRAY p_params LOOP
        IF v_param !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
            RAISE EXCEPTION 'invalid parameter name: %', v_param;
        END IF;
        IF v_idx > 1 THEN v_param_list := v_param_list || ', '; END IF;
        v_param_list := v_param_list || format('p_%I TEXT', v_param);
        v_idx := v_idx + 1;
    END LOOP;
    -- Create actual PL/pgSQL function.  Name + return type are validated
    -- above so plain %s is safe here; p_body is intentionally arbitrary
    -- SQL (that is the feature).
    v_sql := format(
        'CREATE OR REPLACE FUNCTION pdb_udf_%I(%s) RETURNS %s AS $udf$ BEGIN RETURN (%s); END; $udf$ LANGUAGE plpgsql',
        p_name, v_param_list, p_return_type, p_body
    );
    EXECUTE v_sql;
    -- Store metadata
    INSERT INTO pdb_user_functions (func_name, param_names, body, return_type, description)
    VALUES (p_name, p_params, p_body, p_return_type, p_desc)
    ON CONFLICT (func_name) DO UPDATE SET
        param_names = EXCLUDED.param_names,
        body = EXCLUDED.body,
        return_type = EXCLUDED.return_type,
        description = EXCLUDED.description;
    RETURN true;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_define_function(text, text[], text, text, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_drop_function(p_name TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_func RECORD;
    v_param_list TEXT := '';
    v_param TEXT;
    v_idx INTEGER := 1;
BEGIN
    -- Defense in depth: names come from pdb_user_functions, which
    -- pdb_define_function validates, but a row written into that table any
    -- other way skips the check; re-validate here so no stored name can
    -- inject SQL.
    IF p_name IS NULL OR p_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
        RAISE EXCEPTION 'invalid function name: %', p_name;
    END IF;
    SELECT * INTO v_func FROM pdb_user_functions WHERE func_name = p_name;
    IF NOT FOUND THEN RETURN false; END IF;
    FOREACH v_param IN ARRAY v_func.param_names LOOP
        IF v_idx > 1 THEN v_param_list := v_param_list || ', '; END IF;
        v_param_list := v_param_list || 'TEXT';
        v_idx := v_idx + 1;
    END LOOP;
    EXECUTE format('DROP FUNCTION IF EXISTS pdb_udf_%I(%s)', p_name, v_param_list);
    DELETE FROM pdb_user_functions WHERE func_name = p_name;
    RETURN true;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_list_user_functions()
RETURNS TABLE(func_name TEXT, param_names TEXT[], return_type TEXT, description TEXT, created_at TIMESTAMPTZ) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT f.func_name, f.param_names, f.return_type, f.description, f.created_at
    FROM pdb_user_functions f ORDER BY f.func_name;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_define_function(TEXT, TEXT[], TEXT, TEXT, TEXT) IS 'Define a reusable user function (creates PL/pgSQL wrapper). Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_drop_function(TEXT) IS 'Drop a user-defined function.';
COMMENT ON FUNCTION pdb_list_user_functions() IS 'List all user-defined functions.';

-- =============================================================================

-- Bulk Query Results (Return All Statements)

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_bulk_execute(p_statements TEXT[])
RETURNS TABLE(statement_index INTEGER, statement TEXT, row_count BIGINT, result JSONB) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_stmt TEXT;
    v_idx INTEGER := 0;
    v_rc BIGINT;
    v_rows JSONB;
BEGIN
    FOREACH v_stmt IN ARRAY p_statements LOOP
        v_idx := v_idx + 1;
        v_stmt := btrim(v_stmt);
        IF v_stmt = '' THEN CONTINUE; END IF;

        BEGIN
            -- Try to execute and capture results as JSON
            EXECUTE format('SELECT COALESCE(jsonb_agg(_pdb_row_jsonb(t)), ''[]''::jsonb) FROM (%s) t', v_stmt)
                INTO v_rows;
            GET DIAGNOSTICS v_rc = ROW_COUNT;
            statement_index := v_idx;
            statement := v_stmt;
            row_count := COALESCE(jsonb_array_length(v_rows), 0);
            result := v_rows;
            RETURN NEXT;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            -- Non-SELECT statements or errors
            BEGIN
                EXECUTE v_stmt;
                GET DIAGNOSTICS v_rc = ROW_COUNT;
                statement_index := v_idx;
                statement := v_stmt;
                row_count := v_rc;
                result := jsonb_build_object('affected_rows', v_rc);
                RETURN NEXT;
            EXCEPTION
                WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
                WHEN OTHERS THEN
                statement_index := v_idx;
                statement := v_stmt;
                row_count := 0;
                result := jsonb_build_object('error', SQLERRM);
                RETURN NEXT;
            END;
        END;
    END LOOP;
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_bulk_execute(text[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pdb_bulk_execute_text(p_sql TEXT, p_delimiter TEXT DEFAULT ';')
RETURNS TABLE(statement_index INTEGER, statement TEXT, row_count BIGINT, result JSONB) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_stmts TEXT[];
BEGIN
    v_stmts := string_to_array(btrim(p_sql, ' ;'), p_delimiter);
    RETURN QUERY SELECT * FROM pdb_bulk_execute(v_stmts);
END;
$$ LANGUAGE plpgsql;
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION pdb_bulk_execute_text(text, text) FROM PUBLIC;

COMMENT ON FUNCTION pdb_bulk_execute(TEXT[]) IS 'Execute multiple SQL statements and return results from each. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
COMMENT ON FUNCTION pdb_bulk_execute_text(TEXT, TEXT) IS 'Execute semicolon-delimited SQL and return results from each statement. Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';

-- Error codes catalog: every code src/include/pdb_error_codes.h defines.
-- The list is written by hand; scripts/check-error-codes.sh fails when it
-- and the header differ.
CREATE OR REPLACE FUNCTION pdb_error_codes()
RETURNS TABLE(code TEXT, category TEXT, description TEXT)
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY VALUES
        ('PDB.Arithmetic.IntegerOverflow', 'Arithmetic', 'Arithmetic IntegerOverflow'),
        ('PDB.Auth.Expired', 'Auth', 'Auth Expired'),
        ('PDB.Auth.Forbidden', 'Auth', 'Auth Forbidden'),
        ('PDB.Auth.Unauthorized', 'Auth', 'Auth Unauthorized'),
        ('PDB.Constraint.CheckViolation', 'Constraint', 'Constraint CheckViolation'),
        ('PDB.Constraint.ForeignKeyViolation', 'Constraint', 'Constraint ForeignKeyViolation'),
        ('PDB.Constraint.IntegrityViolation', 'Constraint', 'Constraint IntegrityViolation'),
        ('PDB.Constraint.NotNullViolation', 'Constraint', 'Constraint NotNullViolation'),
        ('PDB.Constraint.UniqueViolation', 'Constraint', 'Constraint UniqueViolation'),
        ('PDB.Internal.Error', 'Internal', 'Internal Error'),
        ('PDB.Internal.OutOfMemory', 'Internal', 'Internal OutOfMemory'),
        ('PDB.Internal.SPIFailure', 'Internal', 'Internal SPIFailure'),
        ('PDB.Limit.DatumSize', 'Limit', 'Limit DatumSize'),
        ('PDB.Limit.DegreeCap', 'Limit', 'Limit DegreeCap'),
        ('PDB.Limit.FrontierSize', 'Limit', 'Limit FrontierSize'),
        ('PDB.Limit.ListSize', 'Limit', 'Limit ListSize'),
        ('PDB.Limit.Memory', 'Limit', 'Limit Memory'),
        ('PDB.Limit.ResultRows', 'Limit', 'Limit ResultRows'),
        ('PDB.Limit.Timeout', 'Limit', 'Limit Timeout'),
        ('PDB.Limit.TraversalDepth', 'Limit', 'Limit TraversalDepth'),
        ('PDB.Limit.VisitedNodes', 'Limit', 'Limit VisitedNodes'),
        ('PDB.NotFound.Edge', 'NotFound', 'NotFound Edge'),
        ('PDB.NotFound.Entity', 'NotFound', 'NotFound Entity'),
        ('PDB.NotFound.Function', 'NotFound', 'NotFound Function'),
        ('PDB.NotFound.Graph', 'NotFound', 'NotFound Graph'),
        ('PDB.NotFound.Label', 'NotFound', 'NotFound Label'),
        ('PDB.NotFound.Node', 'NotFound', 'NotFound Node'),
        ('PDB.Parse.InvalidToken', 'Parse', 'Parse InvalidToken'),
        ('PDB.Parse.NullByte', 'Parse', 'Parse NullByte'),
        ('PDB.Parse.SyntaxError', 'Parse', 'Parse SyntaxError'),
        ('PDB.Parse.UnicodeEscape', 'Parse', 'Parse UnicodeEscape'),
        ('PDB.Request.BadParameter', 'Request', 'Request BadParameter'),
        ('PDB.Request.Invalid', 'Request', 'Request Invalid'),
        ('PDB.Request.MethodNotAllowed', 'Request', 'Request MethodNotAllowed'),
        ('PDB.Request.RouteNotFound', 'Request', 'Request RouteNotFound'),
        ('PDB.Schema.IndexAlreadyExists', 'Schema', 'Schema IndexAlreadyExists'),
        ('PDB.Schema.IndexNotFound', 'Schema', 'Schema IndexNotFound'),
        ('PDB.Transaction.ConcurrentAccess', 'Transaction', 'Transaction ConcurrentAccess'),
        ('PDB.Transaction.Deadlock', 'Transaction', 'Transaction Deadlock'),
        ('PDB.Transaction.Timeout', 'Transaction', 'Transaction Timeout'),
        ('PDB.Type.InvalidCast', 'Type', 'Type InvalidCast'),
        ('PDB.Type.InvalidValue', 'Type', 'Type InvalidValue'),
        ('PDB.Type.Mismatch', 'Type', 'Type Mismatch'),
        ('PDB.Type.Overflow', 'Type', 'Type Overflow'),
        ('PDB.Unsupported.Clause', 'Unsupported', 'Unsupported Clause'),
        ('PDB.Unsupported.Feature', 'Unsupported', 'Unsupported Feature'),
        ('PDB.Unsupported.Function', 'Unsupported', 'Unsupported Function');
END;
$$;

-- pdb_query_context — get current session query context stack
CREATE OR REPLACE FUNCTION pdb_query_context()
RETURNS TABLE(depth integer, function_name text, query_text text,
              started_at timestamptz, metadata jsonb)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT c.depth, c.function_name, c.query_text,
           c.started_at, c.metadata
    FROM pdb_query_context c
    WHERE c.session_id = pg_backend_pid()::text ORDER BY c.depth;
END;
$$;
