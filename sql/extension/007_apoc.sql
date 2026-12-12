-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Compatibility Procedures
-- ============================================================================
-- These functions implement Neo4j APOC procedures so that Cypher CALL/YIELD
-- works seamlessly: CALL apoc.x.y(...) maps to SELECT * FROM apoc_x_y(...)

-- ---------- apoc.convert ----------

CREATE OR REPLACE FUNCTION apoc_convert_tojson(val JSONB)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT val::TEXT;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_convert_fromjsonmap(json_str TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT json_str::jsonb;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_convert_fromjsonlist(json_str TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT json_str::jsonb;
$$ LANGUAGE sql IMMUTABLE STRICT;

/*
 * apoc.convert.toTree — Convert path results into hierarchical tree structure.
 * Input: JSONB array of paths, where each path is a JSONB array of node IDs.
 *        e.g. [[1,2,3], [1,2,4], [1,5]]
 * Output: JSONB tree with node properties and _children arrays.
 *
 * Usage: SELECT apoc_convert_totree(
 *          '[[1,2,3],[1,2,4],[1,5]]'::jsonb,
 *          false,     -- addRelationships (include edge info)
 *          '_children' -- children key name
 *        );
 */
CREATE OR REPLACE FUNCTION apoc_convert_totree(
    paths JSONB,
    add_relationships BOOLEAN DEFAULT false,
    children_key TEXT DEFAULT '_children'
)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    tree JSONB := '{}'::jsonb;
    path JSONB;
    nid BIGINT;
    node_props JSONB;
    i INTEGER;
    j INTEGER;
    path_len INTEGER;
    node_cache JSONB := '{}'::jsonb;
BEGIN
    IF paths IS NULL OR jsonb_typeof(paths) != 'array' OR jsonb_array_length(paths) = 0 THEN
        RETURN '{}'::jsonb;
    END IF;

    /* Build node cache — lookup all unique node IDs */
    FOR i IN 0..jsonb_array_length(paths)-1 LOOP
        path := paths->i;
        IF jsonb_typeof(path) = 'array' THEN
            FOR j IN 0..jsonb_array_length(path)-1 LOOP
                nid := (path->>j)::bigint;
                IF NOT node_cache ? nid::text THEN
                    SELECT jsonb_build_object(
                        '_id', n.node_id,
                        '_type', n.node_type
                    ) || COALESCE(n.properties, '{}'::jsonb)
                    INTO node_props
                    FROM pdb_nodes n WHERE n.node_id = nid;

                    IF node_props IS NOT NULL THEN
                        node_cache := node_cache || jsonb_build_object(nid::text, node_props);
                    END IF;
                END IF;
            END LOOP;
        END IF;
    END LOOP;

    /* Build tree by inserting each path */
    FOR i IN 0..jsonb_array_length(paths)-1 LOOP
        path := paths->i;
        IF jsonb_typeof(path) != 'array' OR jsonb_array_length(path) = 0 THEN
            CONTINUE;
        END IF;

        path_len := jsonb_array_length(path);

        /* Initialize root if needed */
        nid := (path->>0)::bigint;
        IF tree = '{}'::jsonb THEN
            tree := COALESCE(node_cache->(nid::text), jsonb_build_object('_id', nid));
        END IF;

        /* For single-node paths, nothing more to do */
        IF path_len <= 1 THEN
            CONTINUE;
        END IF;

        /* Walk down the tree, creating children as needed */
        DECLARE
            json_path TEXT[] := ARRAY[]::TEXT[];
            child_node JSONB;
            children JSONB;
            found BOOLEAN;
            k INTEGER;
            child_id BIGINT;
        BEGIN
            FOR j IN 1..path_len-1 LOOP
                nid := (path->>j)::bigint;
                child_node := COALESCE(node_cache->(nid::text), jsonb_build_object('_id', nid));

                /* Get current children array at this path */
                IF array_length(json_path, 1) IS NULL OR array_length(json_path, 1) = 0 THEN
                    children := COALESCE(tree->children_key, '[]'::jsonb);
                ELSE
                    children := COALESCE(tree #> (json_path || ARRAY[children_key]), '[]'::jsonb);
                END IF;

                /* Check if this child already exists */
                found := false;
                IF jsonb_typeof(children) = 'array' THEN
                    FOR k IN 0..jsonb_array_length(children)-1 LOOP
                        child_id := COALESCE((children->k->>'_id')::bigint, -1);
                        IF child_id = nid THEN
                            found := true;
                            json_path := json_path || ARRAY[children_key, k::text];
                            EXIT;
                        END IF;
                    END LOOP;
                END IF;

                IF NOT found THEN
                    /* Append new child */
                    IF jsonb_typeof(children) != 'array' THEN
                        children := '[]'::jsonb;
                    END IF;
                    children := children || jsonb_build_array(child_node);

                    IF array_length(json_path, 1) IS NULL OR array_length(json_path, 1) = 0 THEN
                        tree := jsonb_set(tree, ARRAY[children_key], children);
                    ELSE
                        tree := jsonb_set(tree, json_path || ARRAY[children_key], children);
                    END IF;

                    json_path := json_path || ARRAY[children_key, (jsonb_array_length(children)-1)::text];
                END IF;
            END LOOP;
        END;
    END LOOP;

    RETURN tree;
END;
$$ LANGUAGE plpgsql STABLE;

-- ---------- apoc.coll ----------

CREATE OR REPLACE FUNCTION apoc_coll_union(a JSONB, b JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Each value once, the first of each, over a then b.  jsonb equality
    -- is Cypher's equivalence here: 1 and 1.0 one value at any depth of a
    -- list or map, '1' and 1 two, null one value.
    SELECT COALESCE(jsonb_agg(elem ORDER BY ord), '[]'::jsonb)
    FROM (SELECT DISTINCT ON (elem) elem, ord
          FROM (SELECT x.elem, x.ord
                  FROM jsonb_array_elements(a) WITH ORDINALITY AS x(elem, ord)
                UNION ALL
                SELECT y.elem, jsonb_array_length(a) + y.ord
                  FROM jsonb_array_elements(b) WITH ORDINALITY AS y(elem, ord)) s
          ORDER BY elem, ord) d;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_intersection(a JSONB, b JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- The first of each value of a that b holds (equivalence as in union).
    SELECT COALESCE(jsonb_agg(elem ORDER BY ord), '[]'::jsonb)
    FROM (SELECT DISTINCT ON (elem) elem, ord
          FROM jsonb_array_elements(a) WITH ORDINALITY AS x(elem, ord)
          ORDER BY elem, ord) d
    WHERE elem IN (SELECT e FROM jsonb_array_elements(b) AS e);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_subtract(a JSONB, b JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- The first of each value of a that b does not hold.
    SELECT COALESCE(jsonb_agg(elem ORDER BY ord), '[]'::jsonb)
    FROM (SELECT DISTINCT ON (elem) elem, ord
          FROM jsonb_array_elements(a) WITH ORDINALITY AS x(elem, ord)
          ORDER BY elem, ord) d
    WHERE elem NOT IN (SELECT e FROM jsonb_array_elements(b) AS e);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_contains(coll JSONB, item JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- An element = item, as Cypher's = (jsonb equality: 1 = 1.0 at any
    -- depth); null for a null item, as Cypher's IN answers it.
    SELECT CASE WHEN item = 'null'::jsonb THEN NULL
                ELSE item IN (SELECT e FROM jsonb_array_elements(coll) AS e) END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_sum(coll JSONB)
RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT SUM((elem::TEXT)::DOUBLE PRECISION)
    FROM jsonb_array_elements(coll) AS elem;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_min(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT to_jsonb(MIN((elem #>> '{}')::NUMERIC))
    FROM jsonb_array_elements(coll) AS elem
    WHERE jsonb_typeof(elem) = 'number';
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_max(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT to_jsonb(MAX((elem #>> '{}')::NUMERIC))
    FROM jsonb_array_elements(coll) AS elem
    WHERE jsonb_typeof(elem) = 'number';
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_sorttext(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_agg(elem ORDER BY elem #>> '{}')
    FROM jsonb_array_elements(coll) AS elem;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_reverse(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_agg(elem ORDER BY rn DESC)
    FROM (
        SELECT elem, ROW_NUMBER() OVER () AS rn
        FROM jsonb_array_elements(coll) AS elem
    ) sub;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_toset(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- The first of each value (equivalence as in apoc_coll_union).
    SELECT COALESCE(jsonb_agg(elem ORDER BY ord), '[]'::jsonb)
    FROM (SELECT DISTINCT ON (elem) elem, ord
          FROM jsonb_array_elements(coll) WITH ORDINALITY AS x(elem, ord)
          ORDER BY elem, ord) d;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ---------- apoc.text ----------

CREATE OR REPLACE FUNCTION apoc_text_join(coll JSONB, delimiter TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT string_agg(elem, delimiter ORDER BY rn)
    FROM (
        SELECT elem::TEXT AS elem, ROW_NUMBER() OVER () AS rn
        FROM jsonb_array_elements_text(coll) AS elem
    ) sub;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_replace(original TEXT, search TEXT, replacement TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT regexp_replace(original, search, replacement, 'g');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_capitalize(text_val TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC capitalize: the first character upper-cased, the rest as written
    -- (capitalizeAll does each word)
    SELECT upper(left(text_val, 1)) || substr(text_val, 2);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_camelcase(text_val TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC camelCase is lowerCamel ("hello world" -> helloWorld);
    -- apoc_text_uppercamelcase is the UpperCamel variant.
    SELECT CASE WHEN x = '' THEN x
                ELSE lower(left(x, 1)) || substr(x, 2) END
    FROM (SELECT replace(initcap(regexp_replace(text_val, '[^a-zA-Z0-9]', ' ', 'g')), ' ', '') AS x) s;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_snakecase(text_val TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC snakeCase uses dashes: 'helloWorld test' -> 'hello-world-test'
    SELECT lower(regexp_replace(
        regexp_replace(text_val, '([a-z])([A-Z])', '\1-\2', 'g'),
        '[^a-zA-Z0-9]+', '-', 'g'));
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ---------- apoc.create ----------

CREATE OR REPLACE FUNCTION apoc_create_uuid()
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT gen_random_uuid()::TEXT;
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.map ----------

CREATE OR REPLACE FUNCTION apoc_map_merge(map1 JSONB, map2 JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT map1 || map2;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_map_removekeys(map JSONB, keys JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT map - ARRAY(SELECT jsonb_array_elements_text(keys));
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_map_setkey(map JSONB, key TEXT, val JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_set(map, ARRAY[key], val);
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ---------- apoc.date ----------

-- Java SimpleDateFormat -> PostgreSQL to_char pattern translation
CREATE OR REPLACE FUNCTION _apoc_java_fmt(fmt TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT replace(replace(replace(replace(replace(
               fmt, 'yyyy', 'YYYY'), 'dd', 'DD'),
               'HH', 'HH24'), 'mm', 'MI'), 'ss', 'SS');
$$ LANGUAGE sql IMMUTABLE STRICT;

-- Unit name -> milliseconds-per-unit
CREATE OR REPLACE FUNCTION _apoc_unit_ms(unit TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE lower(unit)
        WHEN 'ms' THEN 1 WHEN 'millis' THEN 1 WHEN 'milliseconds' THEN 1
        WHEN 's' THEN 1000 WHEN 'seconds' THEN 1000
        WHEN 'm' THEN 60000 WHEN 'minutes' THEN 60000
        WHEN 'h' THEN 3600000 WHEN 'hours' THEN 3600000
        WHEN 'd' THEN 86400000 WHEN 'days' THEN 86400000
        ELSE 1 END;
$$ LANGUAGE sql IMMUTABLE STRICT;

DROP FUNCTION IF EXISTS apoc_date_format(BIGINT, TEXT);
CREATE FUNCTION apoc_date_format(epoch BIGINT,
                                 unit TEXT DEFAULT 'ms',
                                 fmt TEXT DEFAULT 'yyyy-MM-dd HH:mm:ss')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC signature: format(time, unit, pattern); UTC like APOC's default
    SELECT to_char(to_timestamp(epoch * _apoc_unit_ms(unit) / 1000.0)
                       AT TIME ZONE 'UTC',
                   _apoc_java_fmt(fmt));
$$ LANGUAGE sql IMMUTABLE STRICT;

DROP FUNCTION IF EXISTS apoc_date_parse(TEXT, TEXT);
CREATE FUNCTION apoc_date_parse(date_str TEXT,
                                unit TEXT DEFAULT 'ms',
                                fmt TEXT DEFAULT 'yyyy-MM-dd HH:mm:ss')
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC signature: parse(text, unit, pattern); result in `unit`
    SELECT (EXTRACT(EPOCH FROM to_timestamp(date_str, _apoc_java_fmt(fmt)))
            * 1000 / _apoc_unit_ms(unit))::BIGINT;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ---------- apoc.math ----------

CREATE OR REPLACE FUNCTION apoc_math_round(val DOUBLE PRECISION, precision_val INTEGER DEFAULT 0)
RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT ROUND(val::NUMERIC, precision_val)::DOUBLE PRECISION;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_math_maxlong()
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT 9223372036854775807::BIGINT;
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_math_minlong()
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT (-9223372036854775808)::BIGINT;
$$ LANGUAGE sql IMMUTABLE;

-- ---------- apoc.meta ----------

CREATE OR REPLACE FUNCTION apoc_meta_type(val JSONB)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE jsonb_typeof(val)
        WHEN 'object' THEN 'MAP'
        WHEN 'array' THEN 'LIST'
        WHEN 'string' THEN 'STRING'
        WHEN 'number' THEN
            CASE WHEN val::TEXT ~ '^\-?[0-9]+$' THEN 'INTEGER' ELSE 'FLOAT' END
        WHEN 'boolean' THEN 'BOOLEAN'
        WHEN 'null' THEN 'NULL'
        ELSE 'UNKNOWN'
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ---------- apoc.coll (C implementations) ----------

-- APOC flattens ONE level by default ([[1,2],[3,[4]]] -> [1,2,3,[4]]);
-- pass a larger depth (or -1) explicitly for recursive flattening.
CREATE OR REPLACE FUNCTION apoc_coll_flatten(arr JSONB, depth INTEGER DEFAULT 1)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_coll_flatten'
LANGUAGE C IMMUTABLE STRICT;

-- ---------- apoc.map (C implementations) ----------

CREATE OR REPLACE FUNCTION apoc_map_frompairs(pairs JSONB)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_map_frompairs'
LANGUAGE C IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_map_fromlists(keys JSONB, vals JSONB)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_map_fromlists'
LANGUAGE C IMMUTABLE STRICT;

-- ---------- apoc.path (C implementations) ----------

CREATE OR REPLACE FUNCTION apoc_path_expand(
    start_node BIGINT,
    rel_filter TEXT DEFAULT '',
    label_filter TEXT DEFAULT '',
    min_depth INTEGER DEFAULT 1,
    max_depth INTEGER DEFAULT 3
) RETURNS TABLE (path JSONB, node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_path_expand'
LANGUAGE C STABLE;

CREATE OR REPLACE FUNCTION apoc_path_expandconfig(
    start_node BIGINT,
    config JSONB
) RETURNS TABLE (path JSONB, node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_path_expandconfig'
LANGUAGE C STRICT STABLE;

CREATE OR REPLACE FUNCTION apoc_path_subgraphnodes(
    start_node BIGINT,
    config JSONB DEFAULT '{}'
) RETURNS TABLE (node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_path_subgraphnodes'
LANGUAGE C STABLE;

-- ---------- apoc.do (C implementations) ----------

CREATE OR REPLACE FUNCTION apoc_do_when(
    condition BOOLEAN,
    if_query TEXT,
    else_query TEXT DEFAULT '',
    params JSONB DEFAULT '{}'
) RETURNS TABLE (value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_do_when'
LANGUAGE C VOLATILE;
COMMENT ON FUNCTION apoc_do_when(boolean, text, text, jsonb) IS
'apoc.do.when: runs if_query when condition holds, else else_query, as SQL with params bound, and returns its rows.
Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION apoc_do_when(boolean, text, text, jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION apoc_do_case(
    conditionals JSONB,
    else_query TEXT DEFAULT '',
    params JSONB DEFAULT '{}'
) RETURNS TABLE (value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_do_case'
LANGUAGE C VOLATILE;
COMMENT ON FUNCTION apoc_do_case(jsonb, text, jsonb) IS
'apoc.do.case: runs the query of the first true condition in conditionals, else else_query, as SQL with params bound, and returns its rows.
Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION apoc_do_case(jsonb, text, jsonb) FROM PUBLIC;

-- ---------- apoc.periodic (C implementations) ----------

CREATE OR REPLACE FUNCTION apoc_periodic_iterate(
    outer_query TEXT,
    action_query TEXT,
    config JSONB DEFAULT '{"batchSize": 1000}'
) RETURNS TABLE (batches BIGINT, total BIGINT, errors BIGINT, errorMessages JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_periodic_iterate'
LANGUAGE C VOLATILE;
COMMENT ON FUNCTION apoc_periodic_iterate(text, text, jsonb) IS
'apoc.periodic.iterate: runs action_query as SQL once per batch of rows of outer_query (config.batchSize), each batch in its own subtransaction.
Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION apoc_periodic_iterate(text, text, jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION apoc_periodic_commit(
    statement TEXT,
    config JSONB DEFAULT '{"limit": 10000}'
) RETURNS TABLE (updates BIGINT, executions BIGINT, runtime FLOAT8,
                 batches BIGINT, failedBatches BIGINT, batchErrors JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'apoc_periodic_commit'
LANGUAGE C STRICT VOLATILE;
COMMENT ON FUNCTION apoc_periodic_commit(text, jsonb) IS
'apoc.periodic.commit: runs statement as SQL repeatedly until it affects no rows (config.limit bounds the batches).
Withheld from PUBLIC: it runs its caller''s SQL text, so the owner grants it to a role on purpose.';
-- Runs its caller's SQL text: withheld from PUBLIC; the owner grants it on purpose.
REVOKE EXECUTE ON FUNCTION apoc_periodic_commit(text, jsonb) FROM PUBLIC;

-- ============================================================================
-- APOC Community Functions Expansion
-- ============================================================================

-- ========== apoc.algo namespace (plpgsql wrappers) ==========

CREATE OR REPLACE FUNCTION apoc_algo_dijkstra(
    start_node BIGINT,
    end_node BIGINT,
    rel_type TEXT DEFAULT '',
    weight_prop TEXT DEFAULT 'weight'
) RETURNS TABLE(path JSONB, weight FLOAT8) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    path_arr JSONB;
    total_weight FLOAT8;
BEGIN
    SELECT jsonb_agg(jsonb_build_object('node_id', d.node_id) ORDER BY d.step),
           MAX(d.distance)
    INTO path_arr, total_weight
    FROM pdb_dijkstra_path(start_node, end_node) d;

    IF path_arr IS NOT NULL THEN
        path := path_arr;
        weight := total_weight;
    ELSE
        path := '[]'::jsonb;
        weight := -1;
    END IF;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION apoc_algo_dijkstrawithdefaultweight(
    start_node BIGINT,
    end_node BIGINT,
    rel_type TEXT DEFAULT '',
    default_weight FLOAT8 DEFAULT 1.0
) RETURNS TABLE(path JSONB, weight FLOAT8) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY SELECT * FROM apoc_algo_dijkstra(start_node, end_node, rel_type, 'weight');
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION apoc_algo_astar(
    start_node BIGINT,
    end_node BIGINT,
    rel_type TEXT DEFAULT '',
    weight_prop TEXT DEFAULT 'weight',
    lat_prop TEXT DEFAULT 'lat',
    lon_prop TEXT DEFAULT 'lon'
) RETURNS TABLE(path JSONB, weight FLOAT8) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    path_arr JSONB;
    total_weight FLOAT8;
BEGIN
    SELECT jsonb_agg(jsonb_build_object('node_id', a.node_id) ORDER BY a.step),
           MAX(a.cost)
    INTO path_arr, total_weight
    FROM pdb_astar_path(start_node, end_node) a;

    IF path_arr IS NOT NULL THEN
        path := path_arr;
        weight := total_weight;
    ELSE
        path := '[]'::jsonb;
        weight := -1;
    END IF;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION apoc_algo_allsimplepaths(
    start_node BIGINT,
    end_node BIGINT,
    rel_types TEXT DEFAULT '',
    max_nodes INTEGER DEFAULT 5
) RETURNS TABLE(path JSONB) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
        SELECT jsonb_agg(jsonb_build_object('node_id', k.node_id) ORDER BY k.step)
        FROM pdb_k_shortest_paths(start_node, end_node, max_nodes) k
        GROUP BY k.path_id
        ORDER BY k.path_id;
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION apoc_algo_shortestpath(
    start_node BIGINT,
    end_node BIGINT,
    rel_type TEXT DEFAULT ''
) RETURNS TABLE(path JSONB) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    raw_path BIGINT[];
    result JSONB;
BEGIN
    SELECT pdb_find_shortest_path(start_node, end_node) INTO raw_path;
    IF raw_path IS NOT NULL THEN
        SELECT jsonb_agg(to_jsonb(u)) INTO result FROM unnest(raw_path) AS u;
    ELSE
        result := '[]'::jsonb;
    END IF;
    path := result;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION apoc_algo_cover(nodes BIGINT[])
RETURNS TABLE(from_node BIGINT, to_node BIGINT) 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
        SELECT s.from_node::BIGINT, s.to_node::BIGINT
        FROM pdb_induced_subgraph(nodes::bigint[]) s;
END;
$$ LANGUAGE plpgsql STABLE;

-- ========== apoc.coll expansion (pure SQL) ==========

CREATE OR REPLACE FUNCTION apoc_coll_pairs(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_array(
        coll->rn::int,
        CASE WHEN rn + 1 < jsonb_array_length(coll) THEN coll->(rn+1)::int ELSE 'null'::jsonb END
    )), '[]'::jsonb)
    FROM generate_series(0, jsonb_array_length(coll) - 1) AS rn;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_pairwithoffset(coll JSONB, ofst INTEGER)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_array(
        coll->rn::int,
        CASE WHEN rn + ofst < jsonb_array_length(coll) THEN coll->(rn+ofst)::int ELSE 'null'::jsonb END
    )), '[]'::jsonb)
    FROM generate_series(0, jsonb_array_length(coll) - 1) AS rn;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_zip(a JSONB, b JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_array(
        CASE WHEN rn < jsonb_array_length(a) THEN a->rn::int ELSE 'null'::jsonb END,
        CASE WHEN rn < jsonb_array_length(b) THEN b->rn::int ELSE 'null'::jsonb END
    )), '[]'::jsonb)
    FROM generate_series(0, GREATEST(jsonb_array_length(a), jsonb_array_length(b)) - 1) AS rn;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_frequencies(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Each value's count, the item the first of its value.
    SELECT COALESCE(jsonb_agg(jsonb_build_object('item', item, 'count', cnt)
                              ORDER BY item::text), '[]'::jsonb)
    FROM (
        SELECT (array_agg(elem ORDER BY ord))[1] AS item, COUNT(*) AS cnt
        FROM jsonb_array_elements(coll) WITH ORDINALITY AS t(elem, ord)
        GROUP BY elem
    ) sub;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_occurrences(coll JSONB, item JSONB)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- How many elements = item; null for a null item.
    SELECT CASE WHEN item = 'null'::jsonb THEN NULL ELSE
        (SELECT COUNT(*) FROM jsonb_array_elements(coll) AS elem WHERE elem = item) END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_split(coll JSONB, sep JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB := '[]'::jsonb;
    current JSONB := '[]'::jsonb;
    elem JSONB;
BEGIN
    -- A null separator matches nothing: null, as Cypher's = answers it.
    IF sep = 'null'::jsonb THEN
        RETURN NULL;
    END IF;
    FOR elem IN SELECT e FROM jsonb_array_elements(coll) AS e
    LOOP
        IF elem = sep THEN
            result := result || jsonb_build_array(current);
            current := '[]'::jsonb;
        ELSE
            current := current || jsonb_build_array(elem);
        END IF;
    END LOOP;
    result := result || jsonb_build_array(current);
    RETURN result;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_partition(coll JSONB, batch_size INTEGER)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(batch), '[]'::jsonb)
    FROM (
        SELECT jsonb_agg(elem ORDER BY rn) AS batch
        FROM (
            SELECT elem, ROW_NUMBER() OVER () - 1 AS rn
            FROM jsonb_array_elements(coll) AS elem
        ) numbered
        GROUP BY rn / batch_size
        ORDER BY MIN(rn)
    ) sub;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_indexof(coll JSONB, item JSONB)
RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- The first index of an element = item, -1 when none is; null for a
    -- null item.
    SELECT CASE WHEN item = 'null'::jsonb THEN NULL ELSE COALESCE(
        (SELECT (x.ord - 1)::int
           FROM jsonb_array_elements(coll) WITH ORDINALITY AS x(elem, ord)
          WHERE x.elem = item
          ORDER BY x.ord LIMIT 1),
        -1) END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_avg(coll JSONB)
RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT AVG((elem #>> '{}')::DOUBLE PRECISION)
    FROM jsonb_array_elements(coll) AS elem
    WHERE jsonb_typeof(elem) = 'number';
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_stdev(coll JSONB)
RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC stdev is bias-corrected (sample) standard deviation
    SELECT STDDEV_SAMP((elem #>> '{}')::DOUBLE PRECISION)
    FROM jsonb_array_elements(coll) AS elem
    WHERE jsonb_typeof(elem) = 'number';
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_shuffle(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_agg(elem ORDER BY random())
    FROM jsonb_array_elements(coll) AS elem;
$$ LANGUAGE sql VOLATILE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_randomitem(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coll->(floor(random() * jsonb_array_length(coll))::int);
$$ LANGUAGE sql VOLATILE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_disjunction(a JSONB, b JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- The first of each value held by one list and not the other.
    SELECT COALESCE(jsonb_agg(elem ORDER BY ord), '[]'::jsonb)
    FROM (SELECT DISTINCT ON (elem) elem, ord
          FROM (SELECT x.elem, x.ord
                  FROM jsonb_array_elements(a) WITH ORDINALITY AS x(elem, ord)
                 WHERE x.elem NOT IN (SELECT e FROM jsonb_array_elements(b) AS e)
                UNION ALL
                SELECT y.elem, jsonb_array_length(a) + y.ord
                  FROM jsonb_array_elements(b) WITH ORDINALITY AS y(elem, ord)
                 WHERE y.elem NOT IN (SELECT e FROM jsonb_array_elements(a) AS e)) s
          ORDER BY elem, ord) d;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_containsall(coll JSONB, items JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Every item = some element; a null item matches nothing.
    SELECT NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(items) AS item
        WHERE item = 'null'::jsonb
           OR item NOT IN (SELECT e FROM jsonb_array_elements(coll) AS e)
    );
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_sort(coll JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_agg(elem ORDER BY
        CASE WHEN jsonb_typeof(elem) = 'number' THEN (elem #>> '{}')::NUMERIC END,
        elem #>> '{}' COLLATE "C"
    )
    FROM jsonb_array_elements(coll) AS elem;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_removeall(coll JSONB, to_remove JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(elem), '[]'::jsonb)
    FROM jsonb_array_elements(coll) AS elem
    WHERE elem NOT IN (SELECT e FROM jsonb_array_elements(to_remove) AS e);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_coll_containssorted(coll JSONB, item JSONB)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- As apoc_coll_contains: the order is not relied on.
    SELECT CASE WHEN item = 'null'::jsonb THEN NULL
                ELSE item IN (SELECT e FROM jsonb_array_elements(coll) AS e) END;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ========== apoc.text expansion (pure SQL) ==========

CREATE OR REPLACE FUNCTION apoc_text_lpad(text_val TEXT, length INTEGER, pad_char TEXT DEFAULT ' ')
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT lpad(text_val, length, pad_char);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_rpad(text_val TEXT, length INTEGER, pad_char TEXT DEFAULT ' ')
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT rpad(text_val, length, pad_char);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_clean(text_val TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC clean: lowercase and strip everything non-alphanumeric
    SELECT lower(regexp_replace(text_val, '[^a-zA-Z0-9]+', '', 'g'));
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_comparecleaned(a TEXT, b TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT apoc_text_clean(a) = apoc_text_clean(b);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_split(text_val TEXT, delimiter TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_agg(to_jsonb(part))
    FROM unnest(string_to_array(text_val, delimiter)) AS part;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_regexgroups(text_val TEXT, regex TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC regexGroups: each match's whole text, then its groups
    SELECT COALESCE(jsonb_agg(to_jsonb(m)), '[]'::jsonb)
    FROM (
        SELECT regexp_matches(text_val, '(' || regex || ')', 'g') AS m
    ) sub;
$$ LANGUAGE sql IMMUTABLE STRICT;

DROP FUNCTION IF EXISTS apoc_text_charat(TEXT, INTEGER);
CREATE FUNCTION apoc_text_charat(text_val TEXT, idx INTEGER)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC charAt returns the character code (Long), null out of range
    SELECT CASE WHEN s = '' OR s IS NULL THEN NULL
                ELSE ascii(s)::bigint END
    FROM (SELECT substring(text_val FROM idx + 1 FOR 1) AS s) t;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_indexof(text_val TEXT, search TEXT)
RETURNS INTEGER 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(position(search IN text_val) - 1, -1);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_isempty(text_val TEXT)
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT text_val IS NULL OR btrim(text_val) = '';
$$ LANGUAGE sql IMMUTABLE;

DROP FUNCTION IF EXISTS apoc_text_bytes(TEXT);
CREATE FUNCTION apoc_text_bytes(text_val TEXT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC returns the UTF-8 byte values, not the byte count
    SELECT COALESCE(jsonb_agg(get_byte(b, i)), '[]'::jsonb)
    FROM (SELECT convert_to(text_val, 'UTF8') AS b) t,
         generate_series(0, octet_length(text_val) - 1) AS i;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_random(length INTEGER, valid_chars TEXT DEFAULT 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789')
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT string_agg(substring(valid_chars FROM (floor(random() * char_length(valid_chars))::int + 1) FOR 1), '')
    FROM generate_series(1, length);
$$ LANGUAGE sql VOLATILE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_slug(text_val TEXT, delimiter TEXT DEFAULT '-')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC slug preserves case and replaces each non-alphanumeric run
    -- with the delimiter (including a trailing one): 'Hello, World!'
    -- -> 'Hello-World-'
    SELECT regexp_replace(text_val, '[^a-zA-Z0-9]+', delimiter, 'g');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_uppercamelcase(text_val TEXT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT replace(initcap(regexp_replace(text_val, '[^a-zA-Z0-9]', ' ', 'g')), ' ', '');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_format(template TEXT, params JSONB)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result TEXT := '';
    parts TEXT[];
    i INTEGER;
BEGIN
    IF jsonb_typeof(params) = 'array' THEN
        parts := string_to_array(template, '%s');
        FOR i IN 1..array_length(parts, 1)
        LOOP
            result := result || parts[i];
            IF i < array_length(parts, 1) AND i - 1 < jsonb_array_length(params) THEN
                result := result || (params->>(i-1));
            END IF;
        END LOOP;
    ELSE
        result := template;
    END IF;
    RETURN result;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- ========== apoc.map expansion ==========

CREATE OR REPLACE FUNCTION apoc_map_fromvalues(vals JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB := '{}'::jsonb;
    i INTEGER;
BEGIN
    IF jsonb_typeof(vals) = 'array' THEN
        FOR i IN 0..jsonb_array_length(vals) / 2 - 1
        LOOP
            result := jsonb_set(result, ARRAY[vals->>(i*2)], vals->(i*2+1));
        END LOOP;
    END IF;
    RETURN result;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- A node or relationship lists its user properties only (pdb_entity_user_props).
CREATE OR REPLACE FUNCTION apoc_map_sortedproperties(map JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_array(key, value) ORDER BY key COLLATE "C"), '[]'::jsonb)
    FROM jsonb_each(pdb_entity_user_props(map));
$$ LANGUAGE sql IMMUTABLE STRICT;

-- apoc.map.values(map, keys = [], addNullsForMissing = false): the values of
-- the named keys in the keys' order, as APOC answers.  No keys answers an
-- empty list; a key the map lacks gives a null entry only when the flag is
-- true.  A node's or relationship's engine keys are not its properties.
-- Keys must be a list (anything else answers null), and only its strings
-- name keys.
CREATE OR REPLACE FUNCTION apoc_map_values(map JSONB, keys JSONB DEFAULT '[]'::jsonb,
                                           add_nulls_for_missing BOOLEAN DEFAULT false)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN keys IS NULL THEN '[]'::jsonb
        WHEN jsonb_typeof(keys) <> 'array' THEN NULL
        WHEN jsonb_array_length(keys) = 0 THEN '[]'::jsonb
        WHEN map IS NULL OR jsonb_typeof(map) <> 'object' THEN NULL
        ELSE (SELECT COALESCE(jsonb_agg(COALESCE(u.props -> (k.elem #>> '{}'), 'null'::jsonb)
                                        ORDER BY k.ord), '[]'::jsonb)
                FROM (SELECT pdb_entity_user_props(map) AS props) u,
                     jsonb_array_elements(keys) WITH ORDINALITY AS k(elem, ord)
               WHERE jsonb_typeof(k.elem) = 'string'
                 AND (COALESCE(add_nulls_for_missing, false) OR u.props ? (k.elem #>> '{}')))
    END;
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_map_keys(map JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(to_jsonb(key) ORDER BY key COLLATE "C"), '[]'::jsonb)
    FROM jsonb_each(pdb_entity_user_props(map)) AS kv(key, value);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_map_clean(map JSONB, keys_to_remove JSONB, vals_to_remove JSONB)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC clean always drops null-valued entries, plus listed keys and
    -- listed values (value comparison is type-sensitive: 1 <> '1').
    SELECT COALESCE(
        jsonb_object_agg(kv.key, kv.value),
        '{}'::jsonb
    )
    FROM jsonb_each(map) AS kv(key, value)
    WHERE jsonb_typeof(kv.value) <> 'null'
      AND kv.key NOT IN (SELECT jsonb_array_elements_text(keys_to_remove))
      AND NOT EXISTS (SELECT 1
                      FROM jsonb_array_elements(vals_to_remove) AS rem(v)
                      WHERE rem.v = kv.value);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_map_groupby(coll JSONB, key TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(
        jsonb_object_agg(elem->>key, elem),
        '{}'::jsonb
    )
    FROM jsonb_array_elements(coll) AS elem
    WHERE elem ? key;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_map_groupbymulti(coll JSONB, key TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    result JSONB := '{}'::jsonb;
    elem JSONB;
    k TEXT;
BEGIN
    FOR elem IN SELECT e FROM jsonb_array_elements(coll) AS e
    LOOP
        k := elem->>key;
        IF k IS NOT NULL THEN
            IF result ? k THEN
                result := jsonb_set(result, ARRAY[k], (result->k) || jsonb_build_array(elem));
            ELSE
                result := jsonb_set(result, ARRAY[k], jsonb_build_array(elem));
            END IF;
        END IF;
    END LOOP;
    RETURN result;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_map_fromnodes(lbl TEXT, key TEXT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(
        jsonb_object_agg(properties->>key, properties),
        '{}'::jsonb
    )
    FROM apoc__graph_nodes
    WHERE node_type = lbl
      AND properties ? key;
$$ LANGUAGE sql STABLE;

-- ========== apoc.number namespace ==========

CREATE OR REPLACE FUNCTION apoc_number_format(num DOUBLE PRECISION)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC default locale format: grouping + up to 2 fraction digits,
    -- trailing zeros and bare decimal point trimmed (12345.67 -> '12,345.67',
    -- 1000 -> '1,000').
    SELECT rtrim(rtrim(to_char(num, 'FM999,999,999,999,990.99'), '0'), '.');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_format(num DOUBLE PRECISION, fmt TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT to_char(num, translate(fmt, '#', '9'));
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_parse(text_val TEXT, fmt TEXT DEFAULT '#,##0.##')
RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT to_number(text_val, translate(fmt, '#', '9'))::DOUBLE PRECISION;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_parseint(text_val TEXT)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT text_val::BIGINT;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_parsefloat(text_val TEXT)
RETURNS DOUBLE PRECISION 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT text_val::DOUBLE PRECISION;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ========== apoc.node / apoc.rel namespace ==========

CREATE OR REPLACE FUNCTION apoc_node_labels(nid BIGINT)
RETURNS JSONB 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(to_jsonb(node_labels), '[]'::jsonb)
    FROM apoc__graph_nodes
    WHERE node_id = nid;
$$ LANGUAGE sql STABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_node_degree(nid BIGINT)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COUNT(*)
    FROM apoc__graph_edges
    WHERE from_node = nid OR to_node = nid;
$$ LANGUAGE sql STABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_node_degreein(nid BIGINT)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COUNT(*)
    FROM apoc__graph_edges
    WHERE to_node = nid;
$$ LANGUAGE sql STABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_node_degreeout(nid BIGINT)
RETURNS BIGINT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COUNT(*)
    FROM apoc__graph_edges
    WHERE from_node = nid;
$$ LANGUAGE sql STABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_rel_type(eid BIGINT)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT edge_type
    FROM apoc__graph_edges
    WHERE edge_id = eid;
$$ LANGUAGE sql STABLE STRICT;

-- ========== apoc.util namespace ==========

CREATE OR REPLACE FUNCTION apoc_util_md5(vals JSONB)
RETURNS TEXT 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT md5(vals::text);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_util_validate(predicate BOOLEAN, message TEXT, params JSONB DEFAULT '[]')
RETURNS BOOLEAN 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF predicate THEN
        RAISE EXCEPTION '%', message;
    END IF;
    RETURN true;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.util.sleep(duration): sleeps for duration milliseconds, as APOC's
-- does.
CREATE OR REPLACE FUNCTION apoc_util_sleep(duration_ms FLOAT8)
RETURNS VOID 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT pg_sleep(duration_ms / 1000.0);
$$ LANGUAGE sql VOLATILE STRICT;


-- apoc.coll.duplicates: the values a list holds more than once.
CREATE OR REPLACE FUNCTION apoc_coll_duplicates(coll JSONB)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- The first of each value that appears more than once, in first-seen
    -- order (equivalence as in apoc_coll_union).
    SELECT COALESCE(jsonb_agg(item ORDER BY first_idx), '[]'::jsonb)
    FROM (
        SELECT (array_agg(elem ORDER BY ord))[1] AS item, min(ord) AS first_idx
        FROM jsonb_array_elements(coll) WITH ORDINALITY AS t(elem, ord)
        GROUP BY elem
        HAVING count(*) > 1
    ) d;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- Canonical dotted-name mappings: apoc.node.degree.in -> apoc_node_degree_in
CREATE OR REPLACE FUNCTION apoc_node_degree_in(nid BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT apoc_node_degreein(nid); $$ LANGUAGE sql STABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_node_degree_out(nid BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT apoc_node_degreeout(nid); $$ LANGUAGE sql STABLE STRICT;
