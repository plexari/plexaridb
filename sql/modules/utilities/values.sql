-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- values.sql -- Value helpers callable from Cypher and SQL: scalar MIN/MAX, random,
-- arrays, strings, hashing, bitwise operators, base conversion, JSON
-- pointer and patch, and list predicates.

CREATE OR REPLACE FUNCTION pdb_to_binary(p_value BIGINT)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result TEXT := '';
    v_val BIGINT := abs(p_value);
BEGIN
    IF v_val = 0 THEN RETURN '0b0'; END IF;
    WHILE v_val > 0 LOOP
        v_result := (v_val % 2)::text || v_result;
        v_val := v_val / 2;
    END LOOP;
    IF p_value < 0 THEN v_result := '-' || v_result; END IF;
    RETURN '0b' || v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_to_octal(p_value BIGINT)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result TEXT := '';
    v_val BIGINT := abs(p_value);
BEGIN
    IF v_val = 0 THEN RETURN '0o0'; END IF;
    WHILE v_val > 0 LOOP
        v_result := (v_val % 8)::text || v_result;
        v_val := v_val / 8;
    END LOOP;
    IF p_value < 0 THEN v_result := '-' || v_result; END IF;
    RETURN '0o' || v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_from_hex(p_hex TEXT)
RETURNS BIGINT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_clean TEXT;
    v_result BIGINT := 0;
    v_char TEXT;
    v_digit INT;
BEGIN
    v_clean := lower(regexp_replace(p_hex, '^0x', ''));
    FOR i IN 1..length(v_clean) LOOP
        v_char := substr(v_clean, i, 1);
        IF v_char BETWEEN '0' AND '9' THEN
            v_digit := ascii(v_char) - ascii('0');
        ELSIF v_char BETWEEN 'a' AND 'f' THEN
            v_digit := ascii(v_char) - ascii('a') + 10;
        ELSE
            RETURN NULL;
        END IF;
        v_result := v_result * 16 + v_digit;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_from_binary(p_bin TEXT)
RETURNS BIGINT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_clean TEXT;
    v_result BIGINT := 0;
    v_char TEXT;
BEGIN
    v_clean := regexp_replace(p_bin, '^0b', '');
    FOR i IN 1..length(v_clean) LOOP
        v_char := substr(v_clean, i, 1);
        IF v_char NOT IN ('0', '1') THEN RETURN NULL; END IF;
        v_result := v_result * 2 + v_char::int;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_from_octal(p_oct TEXT)
RETURNS BIGINT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_clean TEXT;
    v_result BIGINT := 0;
    v_char TEXT;
BEGIN
    v_clean := regexp_replace(p_oct, '^0o', '');
    FOR i IN 1..length(v_clean) LOOP
        v_char := substr(v_clean, i, 1);
        IF v_char < '0' OR v_char > '7' THEN RETURN NULL; END IF;
        v_result := v_result * 8 + v_char::int;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_convert_base(p_value BIGINT, p_base INT)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result TEXT := '';
    v_val BIGINT := abs(p_value);
    v_digits TEXT := '0123456789abcdefghijklmnopqrstuvwxyz';
BEGIN
    IF p_base < 2 OR p_base > 36 THEN
        RETURN NULL;
    END IF;
    IF v_val = 0 THEN RETURN '0'; END IF;
    WHILE v_val > 0 LOOP
        v_result := substr(v_digits, (v_val % p_base)::int + 1, 1) || v_result;
        v_val := v_val / p_base;
    END LOOP;
    IF p_value < 0 THEN v_result := '-' || v_result; END IF;
    RETURN v_result;
END;
$$;
COMMENT ON FUNCTION pdb_to_binary(BIGINT) IS 'Convert integer to binary string. Example: SELECT pdb_to_binary(42); → 0b101010';
COMMENT ON FUNCTION pdb_to_octal(BIGINT) IS 'Convert integer to octal string. Example: SELECT pdb_to_octal(255); → 0o377';
COMMENT ON FUNCTION pdb_from_hex(TEXT) IS 'Parse hexadecimal string to integer. Example: SELECT pdb_from_hex(''0xff''); → 255';
COMMENT ON FUNCTION pdb_from_binary(TEXT) IS 'Parse binary string to integer. Example: SELECT pdb_from_binary(''0b101010''); → 42';
COMMENT ON FUNCTION pdb_from_octal(TEXT) IS 'Parse octal string to integer. Example: SELECT pdb_from_octal(''0o377''); → 255';
COMMENT ON FUNCTION pdb_convert_base(BIGINT, INT) IS 'Convert integer to arbitrary base (2-36). Example: SELECT pdb_convert_base(255, 16); → ff';

-- ============================================================================

-- Array Sort with Comparator

-- Sort JSONB arrays by a specified key or custom ordering
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_array_sort(
    p_array JSONB,
    p_key TEXT DEFAULT NULL,
    p_direction TEXT DEFAULT 'asc'
) RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB;
    v_dir TEXT;
BEGIN
    PERFORM pdb_json_require(p_array, 'array', 'p_array');
    IF p_array IS NULL THEN
        RETURN NULL;
    END IF;

    -- asc or desc in any letter case; NULL is asc.
    v_dir := lower(pdb_sql_keyword(coalesce(p_direction, 'asc'), ARRAY['ASC', 'DESC']));

    IF p_key IS NOT NULL THEN
        -- Sort array of objects by a key
        IF v_dir = 'asc' THEN
            SELECT jsonb_agg(elem ORDER BY
                CASE jsonb_typeof(elem->p_key)
                    WHEN 'number' THEN (elem->>p_key)::FLOAT8
                    ELSE NULL
                END ASC NULLS LAST,
                elem->>p_key ASC NULLS LAST
            )
            INTO v_result
            FROM jsonb_array_elements(p_array) AS elem;
        ELSE
            SELECT jsonb_agg(elem ORDER BY
                CASE jsonb_typeof(elem->p_key)
                    WHEN 'number' THEN (elem->>p_key)::FLOAT8
                    ELSE NULL
                END DESC NULLS LAST,
                elem->>p_key DESC NULLS LAST
            )
            INTO v_result
            FROM jsonb_array_elements(p_array) AS elem;
        END IF;
    ELSE
        -- Sort flat array of scalars
        IF v_dir = 'asc' THEN
            SELECT jsonb_agg(elem ORDER BY
                CASE jsonb_typeof(elem)
                    WHEN 'number' THEN (elem#>>'{}')::FLOAT8
                    ELSE NULL
                END ASC NULLS LAST,
                elem#>>'{}' ASC NULLS LAST
            )
            INTO v_result
            FROM jsonb_array_elements(p_array) AS elem;
        ELSE
            SELECT jsonb_agg(elem ORDER BY
                CASE jsonb_typeof(elem)
                    WHEN 'number' THEN (elem#>>'{}')::FLOAT8
                    ELSE NULL
                END DESC NULLS LAST,
                elem#>>'{}' DESC NULLS LAST
            )
            INTO v_result
            FROM jsonb_array_elements(p_array) AS elem;
        END IF;
    END IF;

    RETURN COALESCE(v_result, '[]'::JSONB);
END;
$$;

-- ============================================================================

-- Value Type Detection

-- Runtime type detection for JSONB values
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_is_numeric(p_value JSONB)
RETURNS BOOLEAN
LANGUAGE SQL IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_typeof(p_value) = 'number';
$$;

CREATE OR REPLACE FUNCTION pdb_is_string(p_value JSONB)
RETURNS BOOLEAN
LANGUAGE SQL IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_typeof(p_value) = 'string';
$$;

CREATE OR REPLACE FUNCTION pdb_is_boolean(p_value JSONB)
RETURNS BOOLEAN
LANGUAGE SQL IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_typeof(p_value) = 'boolean';
$$;

CREATE OR REPLACE FUNCTION pdb_is_list(p_value JSONB)
RETURNS BOOLEAN
LANGUAGE SQL IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_typeof(p_value) = 'array';
$$;

CREATE OR REPLACE FUNCTION pdb_is_map(p_value JSONB)
RETURNS BOOLEAN
LANGUAGE SQL IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_typeof(p_value) = 'object';
$$;

COMMENT ON FUNCTION pdb_array_sort(JSONB, TEXT, TEXT) IS
'Sort a JSONB array. For flat arrays, sorts by value. For object arrays, sorts by the specified key.

Parameters:
  p_direction: ''asc'' or ''desc'', in any letter case (default ''asc''; NULL is the default); any other value is an error

Examples:
  SELECT pdb_array_sort(''[3,1,2]'');
  SELECT pdb_array_sort(''[{"name":"b"},{"name":"a"}]'', ''name'');
  SELECT pdb_array_sort(''[1,3,2]'', NULL, ''desc'');
';

-- ============================================================================

-- Map Projection with Regex Selector

-- Select JSONB keys matching a regex pattern
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_map_flatten(p_map JSONB, p_separator TEXT DEFAULT '.')
RETURNS JSONB
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result JSONB := '{}'::JSONB;
    v_key TEXT;
    v_value JSONB;
    v_sub_key TEXT;
    v_sub_value JSONB;
BEGIN
    PERFORM pdb_json_require(p_map, 'object', 'p_map');
    FOR v_key, v_value IN SELECT key, value FROM jsonb_each(p_map)
    LOOP
        IF jsonb_typeof(v_value) = 'object' THEN
            FOR v_sub_key, v_sub_value IN SELECT key, value FROM jsonb_each(v_value)
            LOOP
                v_result := v_result || jsonb_build_object(v_key || p_separator || v_sub_key, v_sub_value);
            END LOOP;
        ELSE
            v_result := v_result || jsonb_build_object(v_key, v_value);
        END IF;
    END LOOP;
    RETURN v_result;
END;
$$;
COMMENT ON FUNCTION pdb_map_flatten(JSONB, TEXT) IS 'Flatten nested JSONB one level deep with a separator.';

-- ============================================================================

-- Scalar (non-aggregation) MAX and MIN functions

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_max(a NUMERIC, b NUMERIC)
RETURNS NUMERIC LANGUAGE sql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT GREATEST(a, b);
$$;

CREATE OR REPLACE FUNCTION pdb_min(a NUMERIC, b NUMERIC)
RETURNS NUMERIC LANGUAGE sql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT LEAST(a, b);
$$;

CREATE OR REPLACE FUNCTION pdb_max(a TEXT, b TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT GREATEST(a, b);
$$;

CREATE OR REPLACE FUNCTION pdb_min(a TEXT, b TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT LEAST(a, b);
$$;

CREATE OR REPLACE FUNCTION pdb_max(a TIMESTAMPTZ, b TIMESTAMPTZ)
RETURNS TIMESTAMPTZ LANGUAGE sql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT GREATEST(a, b);
$$;

CREATE OR REPLACE FUNCTION pdb_min(a TIMESTAMPTZ, b TIMESTAMPTZ)
RETURNS TIMESTAMPTZ LANGUAGE sql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT LEAST(a, b);
$$;

CREATE OR REPLACE FUNCTION pdb_clamp(val NUMERIC, lo NUMERIC, hi NUMERIC)
RETURNS NUMERIC LANGUAGE sql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT GREATEST(lo, LEAST(val, hi));
$$;

COMMENT ON FUNCTION pdb_max(NUMERIC, NUMERIC) IS 'Scalar two-argument MAX (non-aggregation). Returns the greater of two values.';
COMMENT ON FUNCTION pdb_min(NUMERIC, NUMERIC) IS 'Scalar two-argument MIN (non-aggregation). Returns the lesser of two values.';
COMMENT ON FUNCTION pdb_clamp(NUMERIC, NUMERIC, NUMERIC) IS 'Clamp a value to [lo, hi] range.';

-- =============================================================================

-- Seeded RAND() function

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_rand(p_seed INTEGER DEFAULT NULL)
RETURNS DOUBLE PRECISION
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_seed IS NOT NULL THEN
        PERFORM setseed(p_seed::double precision / 2147483647.0);
    END IF;
    RETURN random();
END;
$$;

CREATE OR REPLACE FUNCTION pdb_shuffle(p_arr TEXT[], p_seed INTEGER DEFAULT NULL)
RETURNS TEXT[]
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result TEXT[];
BEGIN
    IF p_seed IS NOT NULL THEN
        PERFORM setseed(p_seed::double precision / 2147483647.0);
    END IF;
    SELECT array_agg(elem ORDER BY random()) INTO v_result
    FROM unnest(p_arr) AS elem;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_shuffle(p_arr INTEGER[], p_seed INTEGER DEFAULT NULL)
RETURNS INTEGER[]
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result INTEGER[];
BEGIN
    IF p_seed IS NOT NULL THEN
        PERFORM setseed(p_seed::double precision / 2147483647.0);
    END IF;
    SELECT array_agg(elem ORDER BY random()) INTO v_result
    FROM unnest(p_arr) AS elem;
    RETURN v_result;
END;
$$;

COMMENT ON FUNCTION pdb_rand(INTEGER) IS
'Random float [0,1). Optional seed for reproducibility.';
COMMENT ON FUNCTION pdb_shuffle(TEXT[], INTEGER) IS
'Shuffle text array. Optional seed for reproducibility.';

-- =============================================================================

-- Ordered array operations (UNION, UNIQUE, etc.)

-- Uses TEXT[] for universal JSON-friendly ordered operations
-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_array_union_ordered(p_a TEXT[], p_b TEXT[])
RETURNS TEXT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result TEXT[];
    v_elem TEXT;
BEGIN
    v_result := p_a;
    FOREACH v_elem IN ARRAY p_b LOOP
        IF NOT v_elem = ANY(v_result) THEN
            v_result := array_append(v_result, v_elem);
        END IF;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_array_unique_ordered(p_arr TEXT[])
RETURNS TEXT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result TEXT[] := '{}';
    v_elem TEXT;
BEGIN
    FOREACH v_elem IN ARRAY p_arr LOOP
        IF NOT v_elem = ANY(v_result) THEN
            v_result := array_append(v_result, v_elem);
        END IF;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_array_intersect_ordered(p_a TEXT[], p_b TEXT[])
RETURNS TEXT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result TEXT[] := '{}';
    v_elem TEXT;
BEGIN
    FOREACH v_elem IN ARRAY p_a LOOP
        IF v_elem = ANY(p_b) AND NOT v_elem = ANY(v_result) THEN
            v_result := array_append(v_result, v_elem);
        END IF;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_array_subtract_ordered(p_a TEXT[], p_b TEXT[])
RETURNS TEXT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result TEXT[] := '{}';
    v_elem TEXT;
BEGIN
    FOREACH v_elem IN ARRAY p_a LOOP
        IF NOT v_elem = ANY(p_b) THEN
            v_result := array_append(v_result, v_elem);
        END IF;
    END LOOP;
    RETURN v_result;
END;
$$;

-- Integer overloads for common numeric use
CREATE OR REPLACE FUNCTION pdb_array_union_ordered(p_a INTEGER[], p_b INTEGER[])
RETURNS INTEGER[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result INTEGER[];
    v_elem INTEGER;
BEGIN
    v_result := p_a;
    FOREACH v_elem IN ARRAY p_b LOOP
        IF NOT v_elem = ANY(v_result) THEN
            v_result := array_append(v_result, v_elem);
        END IF;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_array_unique_ordered(p_arr INTEGER[])
RETURNS INTEGER[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result INTEGER[] := '{}';
    v_elem INTEGER;
BEGIN
    FOREACH v_elem IN ARRAY p_arr LOOP
        IF NOT v_elem = ANY(v_result) THEN
            v_result := array_append(v_result, v_elem);
        END IF;
    END LOOP;
    RETURN v_result;
END;
$$;

COMMENT ON FUNCTION pdb_array_union_ordered(TEXT[], TEXT[]) IS
'Union of two arrays preserving insertion order. First array elements first, then new from second.';
COMMENT ON FUNCTION pdb_array_unique_ordered(TEXT[]) IS
'Remove duplicates preserving first-occurrence order.';
COMMENT ON FUNCTION pdb_array_intersect_ordered(TEXT[], TEXT[]) IS
'Intersection preserving order from first array.';
COMMENT ON FUNCTION pdb_array_subtract_ordered(TEXT[], TEXT[]) IS
'Subtract second from first, preserving order.';

-- ============================================================================

-- String to List type transform

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_string_to_list(p_str TEXT, p_delimiter TEXT DEFAULT ',')
RETURNS TEXT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_str IS NULL THEN RETURN NULL; END IF;
    RETURN string_to_array(trim(both '[]' FROM p_str), p_delimiter);
END;
$$;

CREATE OR REPLACE FUNCTION pdb_string_to_int_list(p_str TEXT, p_delimiter TEXT DEFAULT ',')
RETURNS INTEGER[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts TEXT[];
    v_result INTEGER[];
    v_i INTEGER;
BEGIN
    IF p_str IS NULL THEN RETURN NULL; END IF;
    v_parts := string_to_array(trim(both '[]' FROM p_str), p_delimiter);
    v_result := ARRAY[]::INTEGER[];
    FOR v_i IN 1..array_length(v_parts, 1) LOOP
        v_result := v_result || trim(v_parts[v_i])::INTEGER;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_string_to_float_list(p_str TEXT, p_delimiter TEXT DEFAULT ',')
RETURNS FLOAT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_parts TEXT[];
    v_result FLOAT[];
    v_i INTEGER;
BEGIN
    IF p_str IS NULL THEN RETURN NULL; END IF;
    v_parts := string_to_array(trim(both '[]' FROM p_str), p_delimiter);
    v_result := ARRAY[]::FLOAT[];
    FOR v_i IN 1..array_length(v_parts, 1) LOOP
        v_result := v_result || trim(v_parts[v_i])::FLOAT;
    END LOOP;
    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_json_to_text_list(p_json JSONB)
RETURNS TEXT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_json_require(p_json, 'array', 'p_json');
    IF p_json IS NULL THEN RETURN NULL; END IF;
    RETURN ARRAY(SELECT jsonb_array_elements_text(p_json));
END;
$$;

CREATE OR REPLACE FUNCTION pdb_json_to_float_list(p_json JSONB)
RETURNS FLOAT[]
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_json_require(p_json, 'array', 'p_json');
    IF p_json IS NULL THEN RETURN NULL; END IF;
    RETURN ARRAY(SELECT (jsonb_array_elements_text(p_json))::FLOAT);
END;
$$;

COMMENT ON FUNCTION pdb_string_to_list(TEXT, TEXT) IS
'Convert delimited string to TEXT array. Strips [] brackets.';
COMMENT ON FUNCTION pdb_string_to_int_list(TEXT, TEXT) IS
'Convert delimited string to INTEGER array.';
COMMENT ON FUNCTION pdb_string_to_float_list(TEXT, TEXT) IS
'Convert delimited string to FLOAT array (useful for embeddings).';
COMMENT ON FUNCTION pdb_json_to_text_list(JSONB) IS
'Convert JSONB array to TEXT[].';
COMMENT ON FUNCTION pdb_json_to_float_list(JSONB) IS
'Convert JSONB array to FLOAT[] (useful for vector embeddings).';

-- ============================================================================

-- String Find Function

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_string_find(p_haystack TEXT, p_needle TEXT, p_start INTEGER DEFAULT 1)
RETURNS INTEGER
LANGUAGE sql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN p_needle = '' THEN p_start
        WHEN p_start < 1 THEN position(p_needle IN p_haystack)
        WHEN p_start > length(p_haystack) THEN 0
        ELSE
            CASE
                WHEN position(p_needle IN substring(p_haystack FROM p_start)) > 0
                THEN position(p_needle IN substring(p_haystack FROM p_start)) + p_start - 1
                ELSE 0
            END
    END;
$$;

CREATE OR REPLACE FUNCTION pdb_string_find_last(p_haystack TEXT, p_needle TEXT)
RETURNS INTEGER
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_pos INTEGER := 0;
    v_search INTEGER := 1;
    v_found INTEGER;
BEGIN
    IF p_needle = '' THEN
        RETURN length(p_haystack) + 1;
    END IF;
    LOOP
        v_found := position(p_needle IN substring(p_haystack FROM v_search));
        EXIT WHEN v_found = 0;
        v_pos := v_search + v_found - 1;
        v_search := v_pos + 1;
    END LOOP;
    RETURN v_pos;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_string_find_all(p_haystack TEXT, p_needle TEXT)
RETURNS INTEGER[]
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_positions INTEGER[] := ARRAY[]::INTEGER[];
    v_search INTEGER := 1;
    v_found INTEGER;
BEGIN
    IF p_needle = '' THEN
        RETURN v_positions;
    END IF;
    LOOP
        v_found := position(p_needle IN substring(p_haystack FROM v_search));
        EXIT WHEN v_found = 0;
        v_positions := array_append(v_positions, v_search + v_found - 1);
        v_search := v_search + v_found;
    END LOOP;
    RETURN v_positions;
END;
$$;

COMMENT ON FUNCTION pdb_string_find(TEXT, TEXT, INTEGER) IS 'Find first occurrence of needle in haystack from start position (1-based). Returns 0 if not found.';
COMMENT ON FUNCTION pdb_string_find_last(TEXT, TEXT) IS 'Find last occurrence of needle in haystack. Returns 0 if not found.';
COMMENT ON FUNCTION pdb_string_find_all(TEXT, TEXT) IS 'Find all occurrences of needle in haystack. Returns array of 1-based positions.';

-- ============================================================================

-- MD5 and Hash Utility Functions

-- ============================================================================

-- MD5 hash of text (wraps PostgreSQL md5)
CREATE OR REPLACE FUNCTION pdb_md5(p_text TEXT) RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT md5(p_text);
$$ LANGUAGE sql IMMUTABLE;

-- SHA-256 hash of text, over the bytes of the text in the database's
-- encoding, with PostgreSQL's own sha256().
CREATE OR REPLACE FUNCTION pdb_sha256(p_text TEXT) RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT encode(sha256(convert_to(p_text, getdatabaseencoding())), 'hex');
$$ LANGUAGE sql IMMUTABLE;

-- SHA-1 hash of text.  PostgreSQL has no SHA-1 of its own, so this calls
-- pgcrypto's digest() in whichever schema that extension is installed,
-- and says which extension to create when it is absent.  The function is
-- created either way, so the install does not depend on pgcrypto.  It is
-- STABLE, not IMMUTABLE: its answer depends on the catalog, since it
-- fails until pgcrypto is installed.
CREATE OR REPLACE FUNCTION pdb_sha1(p_text TEXT) RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result TEXT;
BEGIN
    EXECUTE format('SELECT encode(%I.digest($1, ''sha1''), ''hex'')',
                   _pdb_companion_schema('pgcrypto', 'pdb_sha1'))
       INTO result
      USING convert_to(p_text, getdatabaseencoding());
    RETURN result;
END;
$$ LANGUAGE plpgsql STABLE;

-- Hash-based node fingerprint (type + sorted properties)
CREATE OR REPLACE FUNCTION pdb_node_fingerprint(p_node_id BIGINT) RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT md5(n.node_type || '::' || COALESCE((
        SELECT string_agg(kv.key || '=' || kv.value, ',' ORDER BY kv.key COLLATE "C")
        FROM jsonb_each_text(n.properties) kv
        WHERE NOT pdb_engine_key(kv.key)  -- the engine's own keys (_rev, _uuid, ...) are no content
    ), ''))
    FROM pdb_nodes n WHERE n.node_id = p_node_id;
$$ LANGUAGE sql STABLE;

-- Hash a JSONB value
CREATE OR REPLACE FUNCTION pdb_map_hash(p_data JSONB) RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT md5(p_data::TEXT);
$$ LANGUAGE sql IMMUTABLE;

COMMENT ON FUNCTION pdb_md5(TEXT) IS 'MD5 hash of text string.';
COMMENT ON FUNCTION pdb_sha256(TEXT) IS 'SHA-256 hash of text string.';
COMMENT ON FUNCTION pdb_sha1(TEXT) IS 'SHA-1 hash of text string (requires pgcrypto).';
COMMENT ON FUNCTION pdb_node_fingerprint(BIGINT) IS 'Stable fingerprint of node type + user properties (every key but the engine''s own, pdb_engine_key).';

-- ============================================================================

-- Array Product and Numeric Reductions

-- ============================================================================

-- Product of numeric array elements
CREATE OR REPLACE FUNCTION pdb_array_product(p_arr NUMERIC[]) RETURNS NUMERIC 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result NUMERIC := 1;
    v_elem NUMERIC;
BEGIN
    IF p_arr IS NULL OR array_length(p_arr, 1) IS NULL THEN
        RETURN NULL;
    END IF;
    FOREACH v_elem IN ARRAY p_arr LOOP
        IF v_elem IS NULL THEN
            RETURN NULL;  -- NULL propagation like SQL standard
        END IF;
        v_result := v_result * v_elem;
    END LOOP;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Product of integer array
CREATE OR REPLACE FUNCTION pdb_array_product(p_arr INTEGER[]) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result BIGINT := 1;
    v_elem INTEGER;
BEGIN
    IF p_arr IS NULL OR array_length(p_arr, 1) IS NULL THEN
        RETURN NULL;
    END IF;
    FOREACH v_elem IN ARRAY p_arr LOOP
        IF v_elem IS NULL THEN RETURN NULL; END IF;
        v_result := v_result * v_elem;
    END LOOP;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Product of float array
CREATE OR REPLACE FUNCTION pdb_array_product(p_arr FLOAT[]) RETURNS FLOAT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result FLOAT := 1;
    v_elem FLOAT;
BEGIN
    IF p_arr IS NULL OR array_length(p_arr, 1) IS NULL THEN
        RETURN NULL;
    END IF;
    FOREACH v_elem IN ARRAY p_arr LOOP
        IF v_elem IS NULL THEN RETURN NULL; END IF;
        v_result := v_result * v_elem;
    END LOOP;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Product of JSONB array of numbers
CREATE OR REPLACE FUNCTION pdb_json_array_product(p_arr JSONB) RETURNS NUMERIC 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_result NUMERIC := 1;
    v_elem JSONB;
BEGIN
    PERFORM pdb_json_require(p_arr, 'array', 'p_arr');
    IF p_arr IS NULL OR jsonb_array_length(p_arr) = 0 THEN
        RETURN NULL;
    END IF;
    FOR v_elem IN SELECT value FROM jsonb_array_elements(p_arr) LOOP
        IF jsonb_typeof(v_elem) != 'number' THEN
            CONTINUE;
        END IF;
        v_result := v_result * (v_elem)::NUMERIC;
    END LOOP;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_array_product(NUMERIC[]) IS 'Multiply all elements of a numeric array.';
COMMENT ON FUNCTION pdb_array_product(INTEGER[]) IS 'Multiply all elements of an integer array.';
COMMENT ON FUNCTION pdb_array_product(FLOAT[]) IS 'Multiply all elements of a float array.';
COMMENT ON FUNCTION pdb_json_array_product(JSONB) IS 'Multiply all numbers in a JSONB array.';

-- ============================================================================

-- JSON Pointer (RFC 6901) and JSON Patch (RFC 6902)

-- ============================================================================

-- ----------------------------------------------------------------------------
-- pdb_json_pointer_decode(pointer) / pdb_json_pointer_encode(tokens)
--
-- The one decoder and the one encoder of a JSON Pointer.  "" is the whole
-- document (no tokens); any other pointer starts with "/", and each token
-- between slashes reads "~1" as "/" and then "~0" as "~", in that order, so
-- "~01" is the key "~1".  A "~" followed by anything but 0 or 1 is not a
-- pointer.  The encoder writes "~" as "~0" and then "/" as "~1": every key
-- round-trips.  Every JSON Patch path and from, and every path
-- pdb_json_diff emits, goes through them (scripts/check-json-pointer.sh).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_json_pointer_decode(p_pointer TEXT)
RETURNS TEXT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_tok TEXT;
    v_out TEXT[] := '{}';
BEGIN
    IF p_pointer = '' THEN
        RETURN v_out;
    END IF;
    IF left(p_pointer, 1) <> '/' THEN
        RAISE EXCEPTION 'JSON Pointer "%" must be empty or start with "/"', p_pointer
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOREACH v_tok IN ARRAY regexp_split_to_array(substr(p_pointer, 2), '/') LOOP
        IF v_tok ~ '~([^01]|$)' THEN
            RAISE EXCEPTION 'JSON Pointer "%" holds "~" not followed by 0 or 1', p_pointer
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        v_out := v_out || replace(replace(v_tok, '~1', '/'), '~0', '~');
    END LOOP;
    RETURN v_out;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION pdb_json_pointer_encode(p_tokens TEXT[])
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(string_agg('/' || replace(replace(t, '~', '~0'), '/', '~1'), ''
                               ORDER BY n), '')
      FROM unnest(p_tokens) WITH ORDINALITY AS u(t, n);
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ----------------------------------------------------------------------------
-- pdb_json_pointer_get(doc, tokens)
--
-- The value a decoded pointer addresses, or NULL when nothing is there.  An
-- object takes a token as a member name; an array takes only a canonical
-- index (0, or digits without a leading zero) below its length, so "-",
-- "-1" or "01" address nothing.  A JSON null that is there is 'null'.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_json_pointer_get(p_doc JSONB, p_tokens TEXT[])
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_cur JSONB := p_doc;
    v_tok TEXT;
BEGIN
    FOREACH v_tok IN ARRAY coalesce(p_tokens, '{}') LOOP
        CASE jsonb_typeof(v_cur)
        WHEN 'object' THEN
            IF NOT v_cur ? v_tok THEN
                RETURN NULL;
            END IF;
            v_cur := v_cur -> v_tok;
        WHEN 'array' THEN
            IF v_tok !~ '^(0|[1-9][0-9]{0,8})$'
               OR v_tok::int >= jsonb_array_length(v_cur) THEN
                RETURN NULL;
            END IF;
            v_cur := v_cur -> v_tok::int;
        ELSE
            RETURN NULL;
        END CASE;
    END LOOP;
    RETURN v_cur;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ----------------------------------------------------------------------------
-- pdb_json_patch_op(doc, op, path, value, from)
--
-- One RFC 6902 operation over decoded pointers (pdb_json_pointer_decode).
-- add sets an object member, inserts into an array at an index up to its
-- length, or appends at "-"; its parent must exist.  remove, replace and
-- test need their target; move and copy need from, and a move never goes
-- into its own child.  The empty path is the whole document.  A path that
-- is not there raises, never a silent no-op.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pdb_json_patch_op(
    p_doc JSONB,
    p_op TEXT,
    p_path TEXT[],
    p_value JSONB DEFAULT NULL,
    p_from TEXT[] DEFAULT NULL
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_n INT := coalesce(array_length(p_path, 1), 0);
    v_parent TEXT[];
    v_last TEXT;
    v_container JSONB;
    v_idx BIGINT;
    v_val JSONB;
    v_where TEXT := pdb_json_pointer_encode(coalesce(p_path, '{}'));
BEGIN
    IF p_path IS NULL THEN
        RAISE EXCEPTION 'JSON Patch % needs a path', p_op
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF v_n > 0 THEN
        v_parent := p_path[1:v_n - 1];
        v_last := p_path[v_n];
    END IF;

    CASE p_op
    WHEN 'add' THEN
        IF p_value IS NULL THEN
            RAISE EXCEPTION 'JSON Patch add at "%" needs a value', v_where
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        IF v_n = 0 THEN
            RETURN p_value;
        END IF;
        v_container := pdb_json_pointer_get(p_doc, v_parent);
        CASE jsonb_typeof(v_container)
        WHEN 'object' THEN
            RETURN jsonb_set(p_doc, p_path, p_value, true);
        WHEN 'array' THEN
            IF v_last = '-' THEN
                v_idx := jsonb_array_length(v_container);
            ELSIF v_last ~ '^(0|[1-9][0-9]{0,8})$'
                  AND v_last::bigint <= jsonb_array_length(v_container) THEN
                v_idx := v_last::bigint;
            ELSE
                RAISE EXCEPTION 'JSON Patch add at "%": "%" is not an index of the array', v_where, v_last
                    USING ERRCODE = 'invalid_parameter_value';
            END IF;
            RETURN jsonb_insert(p_doc, v_parent || v_idx::text, p_value);
        ELSE
            RAISE EXCEPTION 'JSON Patch add at "%": its parent does not exist or is not a container', v_where
                USING ERRCODE = 'invalid_parameter_value';
        END CASE;
    WHEN 'remove' THEN
        IF v_n = 0 THEN
            RAISE EXCEPTION 'JSON Patch remove cannot remove the whole document'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        IF pdb_json_pointer_get(p_doc, p_path) IS NULL THEN
            RAISE EXCEPTION 'JSON Patch remove at "%": nothing is there', v_where
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        RETURN p_doc #- p_path;
    WHEN 'replace' THEN
        IF p_value IS NULL THEN
            RAISE EXCEPTION 'JSON Patch replace at "%" needs a value', v_where
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        IF v_n = 0 THEN
            RETURN p_value;
        END IF;
        IF pdb_json_pointer_get(p_doc, p_path) IS NULL THEN
            RAISE EXCEPTION 'JSON Patch replace at "%": nothing is there', v_where
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        RETURN jsonb_set(p_doc, p_path, p_value, false);
    WHEN 'move', 'copy' THEN
        IF p_from IS NULL THEN
            RAISE EXCEPTION 'JSON Patch % at "%" needs a from', p_op, v_where
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        v_val := pdb_json_pointer_get(p_doc, p_from);
        IF v_val IS NULL THEN
            RAISE EXCEPTION 'JSON Patch % from "%": nothing is there', p_op,
                pdb_json_pointer_encode(p_from)
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        IF p_op = 'move' THEN
            IF p_from = p_path THEN
                RETURN p_doc;
            END IF;
            IF coalesce(array_length(p_from, 1), 0) < v_n
               AND p_path[1:coalesce(array_length(p_from, 1), 0)] = p_from THEN
                RAISE EXCEPTION 'JSON Patch move from "%" into its own child "%"',
                    pdb_json_pointer_encode(p_from), v_where
                    USING ERRCODE = 'invalid_parameter_value';
            END IF;
            p_doc := pdb_json_patch_op(p_doc, 'remove', p_from);
        END IF;
        RETURN pdb_json_patch_op(p_doc, 'add', p_path, v_val);
    WHEN 'test' THEN
        v_val := pdb_json_pointer_get(p_doc, p_path);
        IF v_val IS NULL OR p_value IS NULL OR v_val <> p_value THEN
            RAISE EXCEPTION 'JSON Patch test failed at "%"', v_where
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        RETURN p_doc;
    ELSE
        RAISE EXCEPTION 'Unknown JSON Patch op: %', p_op
            USING ERRCODE = 'invalid_parameter_value';
    END CASE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Apply a JSON Patch document (an array of operations), each path and from
-- decoded by pdb_json_pointer_decode.
CREATE OR REPLACE FUNCTION pdb_json_patch(
    p_doc JSONB,
    p_patch JSONB
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_op JSONB;
    v_result JSONB := p_doc;
BEGIN
    IF jsonb_typeof(p_patch) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'a JSON Patch document is an array of operations'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR v_op IN SELECT value FROM jsonb_array_elements(p_patch) LOOP
        IF jsonb_typeof(v_op) <> 'object' OR jsonb_typeof(v_op -> 'path') IS DISTINCT FROM 'string' THEN
            RAISE EXCEPTION 'a JSON Patch operation is an object with a string path: %', v_op
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        v_result := pdb_json_patch_op(
            v_result,
            v_op ->> 'op',
            pdb_json_pointer_decode(v_op ->> 'path'),
            v_op -> 'value',
            CASE WHEN v_op ? 'from' THEN pdb_json_pointer_decode(v_op ->> 'from') END
        );
    END LOOP;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- A JSON Patch that turns p_old into p_new: for two objects, one remove,
-- add or replace per top-level member, its path encoded by
-- pdb_json_pointer_encode; otherwise one replace of the whole document
-- (path ""), or nothing when they are equal.
CREATE OR REPLACE FUNCTION pdb_json_diff(
    p_old JSONB,
    p_new JSONB
) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_patch JSONB := '[]'::jsonb;
    v_key TEXT;
BEGIN
    IF jsonb_typeof(p_old) IS DISTINCT FROM 'object'
       OR jsonb_typeof(p_new) IS DISTINCT FROM 'object' THEN
        IF p_old IS NOT DISTINCT FROM p_new THEN
            RETURN v_patch;
        END IF;
        RETURN jsonb_build_array(jsonb_build_object(
            'op', 'replace', 'path', '', 'value', p_new));
    END IF;

    -- Keys removed
    FOR v_key IN SELECT key FROM jsonb_each(p_old) WHERE NOT (p_new ? key) LOOP
        v_patch := v_patch || jsonb_build_array(jsonb_build_object(
            'op', 'remove', 'path', pdb_json_pointer_encode(ARRAY[v_key])));
    END LOOP;

    -- Keys added
    FOR v_key IN SELECT key FROM jsonb_each(p_new) WHERE NOT (p_old ? key) LOOP
        v_patch := v_patch || jsonb_build_array(jsonb_build_object(
            'op', 'add', 'path', pdb_json_pointer_encode(ARRAY[v_key]),
            'value', p_new -> v_key));
    END LOOP;

    -- Keys changed
    FOR v_key IN SELECT key FROM jsonb_each(p_new)
                 WHERE (p_old ? key) AND p_old -> key <> p_new -> key LOOP
        v_patch := v_patch || jsonb_build_array(jsonb_build_object(
            'op', 'replace', 'path', pdb_json_pointer_encode(ARRAY[v_key]),
            'value', p_new -> v_key));
    END LOOP;

    RETURN v_patch;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_json_pointer_decode(TEXT) IS 'Decode an RFC 6901 JSON Pointer into its reference tokens ("~1" is "/", then "~0" is "~"; "" is the whole document).';
COMMENT ON FUNCTION pdb_json_pointer_encode(TEXT[]) IS 'Encode reference tokens as an RFC 6901 JSON Pointer ("~" as "~0", then "/" as "~1").';
COMMENT ON FUNCTION pdb_json_pointer_get(JSONB, TEXT[]) IS 'The value decoded JSON Pointer tokens address in a document, or NULL when nothing is there.';
COMMENT ON FUNCTION pdb_json_patch(JSONB, JSONB) IS 'Apply an RFC 6902 JSON Patch document to a JSONB value.';
COMMENT ON FUNCTION pdb_json_patch_op(JSONB, TEXT, TEXT[], JSONB, TEXT[]) IS 'Apply a single RFC 6902 JSON Patch operation over decoded JSON Pointer tokens.';
COMMENT ON FUNCTION pdb_json_diff(JSONB, JSONB) IS 'Generate an RFC 6902 JSON Patch that turns one JSONB document into another.';

-- ============================================================================

-- Empty Array Handling in Properties

-- ============================================================================

-- Check if a property is an empty array (not null, not missing)
CREATE OR REPLACE FUNCTION pdb_is_empty_array(
    p_value JSONB
) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN p_value IS NOT NULL AND jsonb_typeof(p_value) = 'array' AND jsonb_array_length(p_value) = 0;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Ensure a property is an array (convert null to empty array, leave arrays as-is)
CREATE OR REPLACE FUNCTION pdb_ensure_array(
    p_node_id BIGINT,
    p_property TEXT
) RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_current JSONB;
    v_result JSONB;
BEGIN
    SELECT properties->p_property INTO v_current FROM pdb_nodes WHERE node_id = p_node_id;

    IF v_current IS NULL OR jsonb_typeof(v_current) != 'array' THEN
        UPDATE pdb_nodes
        SET properties = jsonb_set(properties, ARRAY[p_property], '[]'::jsonb, true)
        WHERE node_id = p_node_id
        RETURNING properties INTO v_result;
    ELSE
        SELECT properties INTO v_result FROM pdb_nodes WHERE node_id = p_node_id;
    END IF;

    RETURN v_result;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_is_empty_array(JSONB) IS 'Check if a JSONB value is an empty array.';
COMMENT ON FUNCTION pdb_ensure_array(BIGINT, TEXT) IS 'Ensure a node property is an array (convert null to []).';

-- ============================================================================

-- String Function Edge Cases (contains, starts_with, ends_with)

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_str_contains(p_haystack TEXT, p_needle TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_haystack IS NULL OR p_needle IS NULL THEN
        RETURN NULL;
    END IF;
    IF p_needle = '' THEN
        RETURN TRUE;  -- Per Cypher spec: any string contains empty string
    END IF;
    RETURN position(p_needle IN p_haystack) > 0;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_str_starts_with(p_haystack TEXT, p_needle TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_haystack IS NULL OR p_needle IS NULL THEN
        RETURN NULL;
    END IF;
    IF p_needle = '' THEN
        RETURN TRUE;
    END IF;
    RETURN p_haystack LIKE p_needle || '%';
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_str_ends_with(p_haystack TEXT, p_needle TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_haystack IS NULL OR p_needle IS NULL THEN
        RETURN NULL;
    END IF;
    IF p_needle = '' THEN
        RETURN TRUE;
    END IF;
    RETURN p_haystack LIKE '%' || p_needle;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_str_contains(TEXT, TEXT) IS 'String contains with correct empty string handling (returns true).';
COMMENT ON FUNCTION pdb_str_starts_with(TEXT, TEXT) IS 'String starts_with with correct empty string handling.';
COMMENT ON FUNCTION pdb_str_ends_with(TEXT, TEXT) IS 'String ends_with with correct empty string handling.';

-- ============================================================================

-- ALL/ANY List Predicate Functions

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_list_all(p_arr JSONB, p_predicate TEXT, p_value JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_elem JSONB;
BEGIN
    PERFORM pdb_json_require(p_arr, 'array', 'p_arr');
    IF p_arr IS NULL THEN RETURN FALSE; END IF;
    IF jsonb_array_length(p_arr) = 0 THEN RETURN TRUE; END IF;
    FOR v_elem IN SELECT jsonb_array_elements(p_arr) LOOP
        CASE p_predicate
            WHEN '=' THEN IF v_elem IS DISTINCT FROM p_value THEN RETURN FALSE; END IF;
            WHEN '>' THEN IF NOT (v_elem::text::numeric > p_value::text::numeric) THEN RETURN FALSE; END IF;
            WHEN '<' THEN IF NOT (v_elem::text::numeric < p_value::text::numeric) THEN RETURN FALSE; END IF;
            WHEN '>=' THEN IF NOT (v_elem::text::numeric >= p_value::text::numeric) THEN RETURN FALSE; END IF;
            WHEN '<=' THEN IF NOT (v_elem::text::numeric <= p_value::text::numeric) THEN RETURN FALSE; END IF;
            WHEN '!=' THEN IF v_elem IS NOT DISTINCT FROM p_value THEN RETURN FALSE; END IF;
            ELSE RETURN FALSE;
        END CASE;
    END LOOP;
    RETURN TRUE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_list_any(p_arr JSONB, p_predicate TEXT, p_value JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_elem JSONB;
BEGIN
    PERFORM pdb_json_require(p_arr, 'array', 'p_arr');
    IF p_arr IS NULL THEN RETURN FALSE; END IF;
    FOR v_elem IN SELECT jsonb_array_elements(p_arr) LOOP
        CASE p_predicate
            WHEN '=' THEN IF v_elem IS NOT DISTINCT FROM p_value THEN RETURN TRUE; END IF;
            WHEN '>' THEN IF v_elem::text::numeric > p_value::text::numeric THEN RETURN TRUE; END IF;
            WHEN '<' THEN IF v_elem::text::numeric < p_value::text::numeric THEN RETURN TRUE; END IF;
            WHEN '>=' THEN IF v_elem::text::numeric >= p_value::text::numeric THEN RETURN TRUE; END IF;
            WHEN '<=' THEN IF v_elem::text::numeric <= p_value::text::numeric THEN RETURN TRUE; END IF;
            WHEN '!=' THEN IF v_elem IS DISTINCT FROM p_value THEN RETURN TRUE; END IF;
            ELSE RETURN FALSE;
        END CASE;
    END LOOP;
    RETURN FALSE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_list_none(p_arr JSONB, p_predicate TEXT, p_value JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_json_require(p_arr, 'array', 'p_arr');
    RETURN NOT pdb_list_any(p_arr, p_predicate, p_value);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_list_single(p_arr JSONB, p_predicate TEXT, p_value JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_elem JSONB;
    v_count INTEGER := 0;
BEGIN
    PERFORM pdb_json_require(p_arr, 'array', 'p_arr');
    IF p_arr IS NULL THEN RETURN FALSE; END IF;
    FOR v_elem IN SELECT jsonb_array_elements(p_arr) LOOP
        CASE p_predicate
            WHEN '=' THEN IF v_elem IS NOT DISTINCT FROM p_value THEN v_count := v_count + 1; END IF;
            WHEN '>' THEN IF v_elem::text::numeric > p_value::text::numeric THEN v_count := v_count + 1; END IF;
            WHEN '<' THEN IF v_elem::text::numeric < p_value::text::numeric THEN v_count := v_count + 1; END IF;
            ELSE NULL;
        END CASE;
        IF v_count > 1 THEN RETURN FALSE; END IF;
    END LOOP;
    RETURN v_count = 1;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_list_all(JSONB, TEXT, JSONB) IS 'Check if ALL elements satisfy predicate (short-circuit).';
COMMENT ON FUNCTION pdb_list_any(JSONB, TEXT, JSONB) IS 'Check if ANY element satisfies predicate (short-circuit).';
COMMENT ON FUNCTION pdb_list_none(JSONB, TEXT, JSONB) IS 'Check if NO elements satisfy predicate.';
COMMENT ON FUNCTION pdb_list_single(JSONB, TEXT, JSONB) IS 'Check if exactly ONE element satisfies predicate.';

-- ============================================================================

-- Infinity/NaN Handling in JSONB

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_jsonb_sanitize(p_data JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_key TEXT;
    v_val JSONB;
    v_result JSONB := '{}'::jsonb;
BEGIN
    IF p_data IS NULL THEN RETURN NULL; END IF;
    IF jsonb_typeof(p_data) != 'object' THEN RETURN p_data; END IF;

    FOR v_key, v_val IN SELECT * FROM jsonb_each(p_data) LOOP
        IF jsonb_typeof(v_val) = 'object' THEN
            v_result := jsonb_set(v_result, ARRAY[v_key], pdb_jsonb_sanitize(v_val));
        ELSIF jsonb_typeof(v_val) = 'string' THEN
            IF v_val::text IN ('"Infinity"', '"-Infinity"', '"NaN"', '"infinity"', '"-infinity"', '"nan"') THEN
                v_result := jsonb_set(v_result, ARRAY[v_key], 'null'::jsonb);
            ELSE
                v_result := jsonb_set(v_result, ARRAY[v_key], v_val);
            END IF;
        ELSE
            v_result := jsonb_set(v_result, ARRAY[v_key], v_val);
        END IF;
    END LOOP;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_jsonb_has_special_values(p_data JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_val JSONB;
BEGIN
    PERFORM pdb_json_require(p_data, 'object', 'p_data');
    IF p_data IS NULL THEN RETURN FALSE; END IF;
    FOR v_val IN SELECT value FROM jsonb_each(p_data) LOOP
        IF jsonb_typeof(v_val) = 'string' AND
           v_val::text IN ('"Infinity"', '"-Infinity"', '"NaN"', '"infinity"', '"-infinity"', '"nan"') THEN
            RETURN TRUE;
        END IF;
        IF jsonb_typeof(v_val) = 'object' AND pdb_jsonb_has_special_values(v_val) THEN
            RETURN TRUE;
        END IF;
    END LOOP;
    RETURN FALSE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_jsonb_sanitize(JSONB) IS 'Replace Infinity/NaN string values with null in JSONB.';
COMMENT ON FUNCTION pdb_jsonb_has_special_values(JSONB) IS 'Check if JSONB contains Infinity/NaN strings.';

-- ============================================================================

-- Special Character Handling in JSONB

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_jsonb_escape_value(p_value TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_value IS NULL THEN RETURN NULL; END IF;
    RETURN replace(replace(replace(replace(p_value,
        E'\\', E'\\\\'),
        '"', E'\\"'),
        E'\t', E'\\t'),
        E'\n', E'\\n');
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_jsonb_has_special_chars(p_data JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_val TEXT;
BEGIN
    PERFORM pdb_json_require(p_data, 'object', 'p_data');
    IF p_data IS NULL THEN RETURN FALSE; END IF;
    FOR v_val IN SELECT value::text FROM jsonb_each_text(p_data) LOOP
        IF v_val ~ E'[\\t\\n\\r\\x00-\\x1f]' THEN
            RETURN TRUE;
        END IF;
    END LOOP;
    RETURN FALSE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_jsonb_escape_value(TEXT) IS 'Escape special characters for JSONB storage.';
COMMENT ON FUNCTION pdb_jsonb_has_special_chars(JSONB) IS 'Check if JSONB contains special control characters.';

-- ============================================================================

-- Bitwise Operators

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_bitwise_and(p_a BIGINT, p_b BIGINT) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN p_a & p_b; END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_bitwise_or(p_a BIGINT, p_b BIGINT) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN p_a | p_b; END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_bitwise_xor(p_a BIGINT, p_b BIGINT) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN p_a # p_b; END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_bitwise_not(p_a BIGINT) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN ~p_a; END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_bitwise_shift_left(p_a BIGINT, p_bits INTEGER) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN p_a << p_bits; END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_bitwise_shift_right(p_a BIGINT, p_bits INTEGER) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN p_a >> p_bits; END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_has_flag(p_value BIGINT, p_flag BIGINT) RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN (p_value & p_flag) = p_flag; END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_set_flag(p_value BIGINT, p_flag BIGINT) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN p_value | p_flag; END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION pdb_clear_flag(p_value BIGINT, p_flag BIGINT) RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN RETURN p_value & (~p_flag); END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_bitwise_and(BIGINT, BIGINT) IS 'Bitwise AND operation.';
COMMENT ON FUNCTION pdb_bitwise_or(BIGINT, BIGINT) IS 'Bitwise OR operation.';
COMMENT ON FUNCTION pdb_bitwise_xor(BIGINT, BIGINT) IS 'Bitwise XOR operation.';
COMMENT ON FUNCTION pdb_bitwise_not(BIGINT) IS 'Bitwise NOT operation.';
COMMENT ON FUNCTION pdb_bitwise_shift_left(BIGINT, INTEGER) IS 'Bitwise left shift.';
COMMENT ON FUNCTION pdb_bitwise_shift_right(BIGINT, INTEGER) IS 'Bitwise right shift.';
COMMENT ON FUNCTION pdb_has_flag(BIGINT, BIGINT) IS 'Check if a bitflag is set.';
COMMENT ON FUNCTION pdb_set_flag(BIGINT, BIGINT) IS 'Set a bitflag.';
COMMENT ON FUNCTION pdb_clear_flag(BIGINT, BIGINT) IS 'Clear a bitflag.';

-- =============================================================================

-- Seedable Random Function

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_seeded_random(p_seed FLOAT8)
RETURNS FLOAT8 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM setseed(p_seed);
    RETURN random();
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_random_sample(p_table TEXT, p_count INTEGER, p_seed FLOAT8 DEFAULT NULL)
RETURNS SETOF RECORD 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_seed IS NOT NULL THEN
        PERFORM setseed(p_seed);
    END IF;
    RETURN QUERY EXECUTE format(
        'SELECT * FROM %I ORDER BY random() LIMIT %s',
        p_table, p_count
    );
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_seeded_random(FLOAT8) IS 'Return a random number with a specific seed.';

-- =============================================================================

-- Math Aggregate Consistency (median, mean, etc.)

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_math_median(p_values FLOAT8[])
RETURNS FLOAT8 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_sorted FLOAT8[];
    v_len INTEGER;
BEGIN
    IF p_values IS NULL OR array_length(p_values, 1) IS NULL THEN RETURN NULL; END IF;
    SELECT array_agg(v ORDER BY v) INTO v_sorted FROM unnest(p_values) AS v;
    v_len := array_length(v_sorted, 1);
    IF v_len % 2 = 1 THEN
        RETURN v_sorted[(v_len + 1) / 2];
    ELSE
        RETURN (v_sorted[v_len / 2] + v_sorted[v_len / 2 + 1]) / 2.0;
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

COMMENT ON FUNCTION pdb_math_median(FLOAT8[]) IS 'Calculate median of an array of values.';

-- =============================================================================

-- Math Aggregate in GROUP BY context

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_agg_mean_by_group(p_table TEXT, p_value_col TEXT, p_group_col TEXT)
RETURNS TABLE(group_key TEXT, mean_val FLOAT8, count_val BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT (%I)::text AS group_key, avg((%I)::float8) AS mean_val, count(*) AS count_val FROM %I GROUP BY %I ORDER BY %I',
        p_group_col, p_value_col, p_table, p_group_col, p_group_col
    );
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_agg_stats_by_group(p_table TEXT, p_value_col TEXT, p_group_col TEXT)
RETURNS TABLE(group_key TEXT, mean_val FLOAT8, min_val FLOAT8, max_val FLOAT8, sum_val FLOAT8, count_val BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT (%I)::text, avg((%I)::float8), min((%I)::float8), max((%I)::float8), sum((%I)::float8), count(*) FROM %I GROUP BY %I ORDER BY %I',
        p_group_col, p_value_col, p_value_col, p_value_col, p_value_col, p_table, p_group_col, p_group_col
    );
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION pdb_agg_mean_by_group(TEXT, TEXT, TEXT) IS 'Calculate mean aggregation grouped by a column.';
COMMENT ON FUNCTION pdb_agg_stats_by_group(TEXT, TEXT, TEXT) IS 'Calculate full aggregate statistics grouped by a column.';

-- =============================================================================

-- Multi-Value CASE WHEN Support

-- =============================================================================

CREATE OR REPLACE FUNCTION pdb_case_multi_eval(
    p_expr ANYELEMENT,
    p_when_thens JSONB,
    p_else TEXT DEFAULT NULL
)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_pair JSONB;
    v_vals JSONB;
    v_val TEXT;
BEGIN
    PERFORM pdb_json_require(p_when_thens, 'array', 'p_when_thens');
    -- p_when_thens: [{"when": ["val1","val2"], "then": "result1"}, ...]
    FOR v_pair IN SELECT * FROM jsonb_array_elements(p_when_thens) LOOP
        v_vals := v_pair->'when';
        FOR v_val IN SELECT * FROM jsonb_array_elements_text(v_vals) LOOP
            IF p_expr::text = v_val THEN
                RETURN v_pair->>'then';
            END IF;
        END LOOP;
    END LOOP;
    RETURN p_else;
END;
$$ LANGUAGE plpgsql;
COMMENT ON FUNCTION pdb_case_multi_eval(ANYELEMENT, JSONB, TEXT) IS 'Evaluate a CASE expression with multiple values per WHEN clause.';
