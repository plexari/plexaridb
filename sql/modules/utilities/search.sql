-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- search.sql -- Text search over properties: fuzzy and trigram matching, faceted and
-- scored search, highlighting and duplicate detection.

-- ============================================================================

-- Fuzzy Text Search

-- Trigram-based fuzzy matching via pg_trgm
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_fuzzy_search(
    p_table TEXT,
    p_column TEXT,
    p_search TEXT,
    p_threshold REAL DEFAULT 0.3,
    p_limit INT DEFAULT 20,
    p_id_column TEXT DEFAULT 'id'
)
RETURNS TABLE(id BIGINT, value TEXT, similarity REAL)
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    -- p_id_column names the id column: pdb_nodes/pdb_edges use node_id /
    -- edge_id, not `id`, so a fixed SELECT id::bigint would work only
    -- against tables that happen to have an `id` column.  The default of
    -- 'id' serves a caller targeting an id-named table; PlexariDB engine
    -- tables pass 'node_id' / 'edge_id'.
    RETURN QUERY EXECUTE format(
        'SELECT %2$I::bigint, %3$I::text, %1$I.similarity(%3$I::text, $1)::real
         FROM %4$I
         WHERE %1$I.similarity(%3$I::text, $1) > $2
         ORDER BY %1$I.similarity(%3$I::text, $1) DESC
         LIMIT $3',
        _pdb_companion_schema('pg_trgm', 'pdb_fuzzy_search'),
        p_id_column, p_column, p_table
    ) USING p_search, p_threshold, p_limit;
END;
$$;

COMMENT ON FUNCTION pdb_fuzzy_search(TEXT, TEXT, TEXT, REAL, INT, TEXT) IS
'Fuzzy text search using trigram similarity (pg_trgm).

Parameters:
  p_table: Table to search
  p_column: Text column to match against
  p_search: Search string
  p_threshold: Minimum similarity (0-1, default: 0.3)
  p_limit: Maximum results (default: 20)

Examples:
  SELECT * FROM pdb_fuzzy_search(''persons'', ''name'', ''Jonh'');
  SELECT * FROM pdb_fuzzy_search(''persons'', ''name'', ''alice'', 0.5, 10);
';

CREATE OR REPLACE FUNCTION pdb_levenshtein_distance(p_a TEXT, p_b TEXT)
RETURNS INT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_len_a INT := length(p_a);
    v_len_b INT := length(p_b);
    v_prev INT[];
    v_curr INT[];
    v_cost INT;
BEGIN
    IF v_len_a = 0 THEN RETURN v_len_b; END IF;
    IF v_len_b = 0 THEN RETURN v_len_a; END IF;

    -- Use 1-indexed arrays; index j+1 represents j chars of string b
    FOR j IN 0..v_len_b LOOP
        v_prev[j + 1] := j;
    END LOOP;

    FOR i IN 1..v_len_a LOOP
        v_curr := ARRAY[]::int[];
        v_curr[1] := i;
        FOR j IN 1..v_len_b LOOP
            IF substr(p_a, i, 1) = substr(p_b, j, 1) THEN
                v_cost := 0;
            ELSE
                v_cost := 1;
            END IF;
            v_curr[j + 1] := LEAST(
                v_prev[j + 1] + 1,
                v_curr[j] + 1,
                v_prev[j] + v_cost
            );
        END LOOP;
        v_prev := v_curr;
    END LOOP;

    RETURN v_prev[v_len_b + 1];
END;
$$;

COMMENT ON FUNCTION pdb_levenshtein_distance(TEXT, TEXT) IS
'Calculate Levenshtein edit distance between two strings.

Examples:
  SELECT pdb_levenshtein_distance(''kitten'', ''sitting'');  -- returns 3
  SELECT pdb_levenshtein_distance(''hello'', ''helo'');     -- returns 1
';

-- ============================================================================

-- Simple Faceted Search

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_faceted_search(
    p_label TEXT DEFAULT NULL,
    p_filters JSONB DEFAULT '{}'::jsonb,
    p_facet_keys TEXT[] DEFAULT ARRAY['type', 'status', 'category'],
    p_limit INTEGER DEFAULT 100
)
RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_where TEXT := 'TRUE';
    v_key TEXT;
    v_val JSONB;
    v_results JSONB;
    v_facets JSONB := '{}'::jsonb;
    v_facet_data JSONB;
    v_result_ids JSONB;
BEGIN
    PERFORM pdb_json_require(p_filters, 'object', 'p_filters');
    -- Build WHERE clause from filters
    IF p_label IS NOT NULL THEN
        v_where := v_where || format(' AND %L = ANY(node_labels)', p_label);
    END IF;

    FOR v_key, v_val IN SELECT * FROM jsonb_each(p_filters)
    LOOP
        IF jsonb_typeof(v_val) = 'array' THEN
            -- OR within facet group: property value IN any of the array values
            v_where := v_where || format(
                ' AND properties->>%L IN (SELECT jsonb_array_elements_text(%L::jsonb))',
                v_key, v_val::text
            );
        ELSE
            v_where := v_where || format(
                ' AND properties->>%L = %L',
                v_key, v_val #>> '{}'
            );
        END IF;
    END LOOP;

    -- Get matching node IDs
    EXECUTE format(
        'SELECT jsonb_agg(node_id) FROM (SELECT node_id FROM pdb_nodes WHERE %s LIMIT %s) t',
        v_where, p_limit
    ) INTO v_result_ids;

    -- Compute facets for each key
    FOREACH v_key IN ARRAY p_facet_keys
    LOOP
        EXECUTE format(
            'SELECT COALESCE(jsonb_object_agg(val, cnt), ''{}''::jsonb)
             FROM (
                SELECT properties->>%L AS val, count(*) AS cnt
                FROM pdb_nodes
                WHERE %s AND properties ? %L
                GROUP BY properties->>%L
                ORDER BY count(*) DESC
                LIMIT 50
             ) t',
            v_key, v_where, v_key, v_key
        ) INTO v_facet_data;
        v_facets := v_facets || jsonb_build_object(v_key, v_facet_data);
    END LOOP;

    -- Get total count
    EXECUTE format('SELECT count(*) FROM pdb_nodes WHERE %s', v_where) INTO v_results;

    RETURN jsonb_build_object(
        'total', v_results,
        'node_ids', COALESCE(v_result_ids, '[]'::jsonb),
        'facets', v_facets
    );
END;
$$;

COMMENT ON FUNCTION pdb_faceted_search(TEXT, JSONB, TEXT[], INTEGER) IS
'Faceted search over graph nodes with grouped aggregations.
Returns matching nodes plus facet counts for each specified property key.
Filters support scalar values (AND across keys) and arrays (OR within key).';

-- ============================================================================

-- Match Results Score

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_search_scored(
    p_query TEXT,
    p_keys TEXT[] DEFAULT ARRAY['name', 'title', 'description'],
    p_label TEXT DEFAULT NULL,
    p_limit INTEGER DEFAULT 50
)
RETURNS TABLE(node_id BIGINT, score DOUBLE PRECISION, matched_keys TEXT[], properties JSONB)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_where TEXT := 'TRUE';
    v_score_expr TEXT;
    v_key TEXT;
    v_parts TEXT[] := ARRAY[]::TEXT[];
    v_trgm TEXT := _pdb_companion_schema('pg_trgm', 'pdb_search_scored');
BEGIN
    IF p_label IS NOT NULL THEN
        v_where := v_where || format(' AND %L = ANY(node_labels)', p_label);
    END IF;

    -- Build score expression: sum of similarity scores across keys
    FOREACH v_key IN ARRAY p_keys
    LOOP
        v_parts := v_parts || format(
            'CASE WHEN n.properties->>%L ILIKE ''%%'' || %L || ''%%'' THEN 1.0
                  WHEN n.properties->>%L IS NOT NULL AND %I.similarity(n.properties->>%L, %L::text) > 0.1 THEN %I.similarity(n.properties->>%L, %L::text)::DOUBLE PRECISION
                  ELSE 0.0 END',
            v_key, p_query, v_key, v_trgm, v_key, p_query, v_trgm, v_key, p_query
        );
    END LOOP;

    v_score_expr := '(' || array_to_string(v_parts, ' + ') || ')';

    RETURN QUERY EXECUTE format(
        'SELECT n.node_id, %s AS score, 
                ARRAY(SELECT k FROM unnest(%L::text[]) AS k WHERE n.properties->>k ILIKE ''%%'' || %L || ''%%'') AS matched_keys,
                n.properties
         FROM pdb_nodes n
         WHERE %s AND (%s) > 0
         ORDER BY %s DESC
         LIMIT %s',
        v_score_expr, p_keys, p_query, v_where, v_score_expr, v_score_expr, p_limit
    );
END;
$$;

COMMENT ON FUNCTION pdb_search_scored(TEXT, TEXT[], TEXT, INTEGER) IS
'Search nodes with relevance scoring. Returns score based on substring match + trigram similarity across specified property keys.';

-- ============================================================================

-- Search Result Highlighting

-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_highlight(
    p_text TEXT,
    p_query TEXT,
    p_tag_open TEXT DEFAULT '<b>',
    p_tag_close TEXT DEFAULT '</b>'
)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_pos INTEGER;
    v_result TEXT := p_text;
    v_qlen INTEGER := length(p_query);
    v_offset INTEGER := 0;
BEGIN
    IF p_text IS NULL OR p_query IS NULL OR p_query = '' THEN
        RETURN p_text;
    END IF;

    -- Case-insensitive replacement preserving original case
    v_result := regexp_replace(
        p_text,
        '(' || regexp_replace(p_query, '([.*+?^${}()|[\]\\])', '\\\1', 'g') || ')',
        p_tag_open || '\1' || p_tag_close,
        'gi'
    );

    RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_search_highlighted(
    p_query TEXT,
    p_keys TEXT[] DEFAULT ARRAY['name', 'title', 'description'],
    p_label TEXT DEFAULT NULL,
    p_limit INTEGER DEFAULT 50,
    p_tag_open TEXT DEFAULT '<b>',
    p_tag_close TEXT DEFAULT '</b>'
)
RETURNS TABLE(node_id BIGINT, highlights JSONB, properties JSONB)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_where TEXT := 'TRUE';
    v_key TEXT;
    v_highlight_parts TEXT[] := ARRAY[]::TEXT[];
BEGIN
    IF p_label IS NOT NULL THEN
        v_where := v_where || format(' AND %L = ANY(node_labels)', p_label);
    END IF;

    -- Build highlight JSONB object
    FOREACH v_key IN ARRAY p_keys
    LOOP
        v_highlight_parts := v_highlight_parts || format(
            '%L, CASE WHEN n.properties->>%L ILIKE ''%%'' || %L || ''%%''
                     THEN pdb_highlight(n.properties->>%L, %L, %L, %L)
                     ELSE NULL END',
            v_key, v_key, p_query, v_key, p_query, p_tag_open, p_tag_close
        );
    END LOOP;

    RETURN QUERY EXECUTE format(
        'SELECT n.node_id,
                (SELECT jsonb_object_agg(k, v) FROM (VALUES (%s)) AS t(k, v) WHERE v IS NOT NULL) AS highlights,
                n.properties
         FROM pdb_nodes n
         WHERE %s AND EXISTS (
            SELECT 1 FROM unnest(%L::text[]) AS k WHERE n.properties->>k ILIKE ''%%'' || %L || ''%%''
         )
         ORDER BY n.node_id
         LIMIT %s',
        array_to_string(v_highlight_parts, '), ('),
        v_where, p_keys, p_query, p_limit
    );
END;
$$;

COMMENT ON FUNCTION pdb_highlight(TEXT, TEXT, TEXT, TEXT) IS
'Highlight occurrences of query in text with configurable tags (default <b>...</b>).';
COMMENT ON FUNCTION pdb_search_highlighted(TEXT, TEXT[], TEXT, INTEGER, TEXT, TEXT) IS
'Search nodes and return highlighted matching property values alongside results.';

-- ============================================================================

-- Entity Fusion / Deduplication

-- ============================================================================

-- Find potential duplicate nodes by property similarity
CREATE OR REPLACE FUNCTION pdb_find_duplicates(
    p_node_type TEXT,
    p_key TEXT,
    p_threshold FLOAT DEFAULT 0.8  -- trigram similarity threshold
) RETURNS TABLE(node_a BIGINT, node_b BIGINT, similarity FLOAT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT a.node_id, b.node_id,
                %1$I.similarity(a.properties->>$2, b.properties->>$2)::FLOAT AS sim
         FROM pdb_nodes a
         JOIN pdb_nodes b ON a.node_id < b.node_id
             AND a.node_type = $1 AND b.node_type = $1
         WHERE %1$I.similarity(a.properties->>$2, b.properties->>$2) >= $3
         ORDER BY sim DESC',
        _pdb_companion_schema('pg_trgm', 'pdb_find_duplicates'))
    USING p_node_type, p_key, p_threshold;
END;
$$ LANGUAGE plpgsql STABLE;

-- Find exact duplicates (identical property values for given keys)
CREATE OR REPLACE FUNCTION pdb_find_exact_duplicates(
    p_node_type TEXT,
    p_keys TEXT[]
) RETURNS TABLE(duplicate_group BIGINT, node_id BIGINT, node_type TEXT, properties JSONB) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH fingerprints AS (
        SELECT n.node_id, n.node_type, n.properties,
               md5(string_agg(COALESCE(n.properties->>k.key, ''), '||' ORDER BY k.key COLLATE "C")) AS fp
        FROM pdb_nodes n
        CROSS JOIN unnest(p_keys) AS k(key)
        WHERE n.node_type = p_node_type
        GROUP BY n.node_id, n.node_type, n.properties
    ),
    dupes AS (
        SELECT fp, min(node_id) AS group_id
        FROM fingerprints
        GROUP BY fp
        HAVING count(*) > 1
    )
    SELECT d.group_id, f.node_id, f.node_type, f.properties
    FROM fingerprints f
    JOIN dupes d ON f.fp = d.fp
    ORDER BY d.group_id, f.node_id;
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION pdb_find_duplicates(TEXT, TEXT, FLOAT) IS 'Find potential duplicate nodes by trigram similarity on a property.';
COMMENT ON FUNCTION pdb_find_exact_duplicates(TEXT, TEXT[]) IS 'Find exact duplicate nodes by matching property values.';
