-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Compatibility: apoc.cypher.* (dynamic Cypher execution), apoc.atomic.*
-- (atomic property mutations), apoc.case, apoc.text.phoneticDelta,
-- apoc.math.regr, apoc.stats.degrees, apoc.help
-- ============================================================================
-- Semantics verified against Neo4j 5.15 + APOC 5.15 (see
-- test/differential/cases/apoc-cypher-atomic.json). Notable APOC behaviors
-- reproduced:
--   * apoc.cypher.run/doIt/runWrite/runSchema yield one `value` map per
--     result row; statements without a RETURN clause yield zero rows.
--   * apoc.cypher.runMany splits the statement block on ';' followed by a
--     newline (';' + space does NOT split), numbers rows from 0 PER
--     STATEMENT, appends a row = -1 statistics map after each statement
--     when config.statistics is true (the default), and silently emits
--     NOTHING if any statement fails.
--   * apoc.cypher.runFirstColumnSingle/-Many take the first column of the
--     query. pdb_cypher returns jsonb maps (key order is not preserved),
--     so the first RETURN item's alias is recovered from the statement
--     text; single-column results need no parsing.
--   * apoc.atomic.*: missing properties raise (NotFoundException parity);
--     add/subtract keep Java numeric typing (long op long -> long,
--     anything double -> double, detected via scale() of the argument);
--     concat yields oldValue.toString(); insert on a scalar property
--     first wraps it in a list; remove range-checks the position;
--     update evaluates the operation expression with `n` bound to the
--     container. retryAttempts is accepted and ignored (a single UPDATE
--     is already atomic in PostgreSQL).
--   * apoc.case picks the first pair whose condition is exactly true,
--     falls back to elseQuery, and yields a single empty map when the
--     chosen query is empty. A null condition raises, as APOC's
--     NullPointerException does.
--   * apoc.text.phoneticDelta: US-English soundex of each input plus the
--     positional match count of the two codes (0-4). Null input behaves
--     like '' (delta 0), matching APOC.
--   * apoc.math.regr ignores nodes missing either property and returns
--     NaN columns when no node qualifies. APOC builds the regression
--     WITHOUT an intercept (Apache SimpleRegression(false)): slope =
--     sum(xy)/sum(x^2) and r2 = sum(xy)^2/(sum(x^2)*sum(y^2)), all over
--     RAW (uncentered) sums — verified numerically against Neo4j.
--   * apoc.stats.degrees computes per-node degree over ALL nodes (zeros
--     included): mean = sum(degree)/total node count, total = matching
--     edge count, percentiles over the per-node degree distribution.
--     'T>' = outgoing, '<T' = incoming, 'T' = both, '|' separates tokens.
--   * apoc.help lists this catalog's apoc_* functions (PostgreSQL folds
--     identifiers to lower case, so camelCase in names is not recoverable;
--     doc text is not replicated).
-- Known limitations (documented divergences):
--   * run/runManyReadOnly/case do not enforce Neo4j's read-only transaction
--     mode; write statements succeed instead of raising Forbidden.
--   * runTimeboxed is not implemented: a SQL function cannot interrupt an
--     in-flight statement after a timeout in PostgreSQL.

-- ---------- internal helpers ----------

-- Execute a Cypher statement and return its result rows, hiding the
-- synthetic mutation-statistics row pdb_cypher emits for RETURN-less
-- write statements (APOC yields zero rows for those). When invoked
-- under the Bolt server, the engine's column-order flag is inherited by
-- nested pdb_cypher calls and injects a synthetic "" key into each row;
-- strip it so the yielded value maps match APOC exactly.
CREATE OR REPLACE FUNCTION _apoc_cypher_rows(statement TEXT, params JSONB)
RETURNS SETOF JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT r - ''::TEXT FROM pdb_cypher(statement, params) r
    WHERE NOT (jsonb_typeof(r) = 'object' AND r ? '_mutation_stats');
$$ LANGUAGE sql VOLATILE;

-- Best-effort recovery of the first RETURN item's alias (or expression
-- text) from a Cypher statement: scan the text after the first RETURN
-- keyword up to the first top-level comma, honoring quotes and brackets,
-- then strip trailing ORDER BY/SKIP/LIMIT and a final AS alias.
CREATE OR REPLACE FUNCTION _apoc_cypher_first_alias(statement TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    rest  TEXT;
    item  TEXT := '';
    ch    TEXT;
    q     TEXT := NULL;   -- active quote char, if any
    depth INTEGER := 0;
    i     INTEGER;
    n     INTEGER;
    alias TEXT;
BEGIN
    rest := substring(statement FROM '(?i)\mRETURN\M\s*(?:DISTINCT\s+)?(.*)$');
    IF rest IS NULL THEN
        RETURN NULL;
    END IF;
    n := length(rest);
    i := 1;
    WHILE i <= n LOOP
        ch := substr(rest, i, 1);
        IF q IS NOT NULL THEN
            IF ch = q THEN q := NULL; END IF;
        ELSIF ch IN ('''', '"', '`') THEN
            q := ch;
        ELSIF ch IN ('(', '[', '{') THEN
            depth := depth + 1;
        ELSIF ch IN (')', ']', '}') THEN
            depth := depth - 1;
        ELSIF ch = ',' AND depth = 0 THEN
            EXIT;
        END IF;
        item := item || ch;
        i := i + 1;
    END LOOP;
    item := btrim(item);
    item := regexp_replace(item, '(?i)\s+(ORDER\s+BY|SKIP|LIMIT)\s.*$', '');
    alias := substring(item FROM '(?i)\s+AS\s+`?([^`]+?)`?\s*$');
    RETURN COALESCE(alias, item);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Pick the "first column" key of a result row: unambiguous for
-- single-key rows; otherwise use the parsed first RETURN alias; fall
-- back to an arbitrary (but stable) key.
CREATE OR REPLACE FUNCTION _apoc_cypher_first_key(r JSONB, statement TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    k TEXT;
BEGIN
    SELECT key INTO k FROM jsonb_object_keys(r) AS t(key);
    IF (SELECT count(*) FROM jsonb_object_keys(r)) = 1 THEN
        RETURN k;
    END IF;
    IF r ? _apoc_cypher_first_alias(statement) THEN
        RETURN _apoc_cypher_first_alias(statement);
    END IF;
    RETURN k;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ---------- apoc.cypher procedures ----------

CREATE OR REPLACE FUNCTION apoc_cypher_run(statement TEXT, params JSONB DEFAULT '{}')
RETURNS TABLE (value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_cypher_rows(statement, params);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_cypher_doit(statement TEXT, params JSONB DEFAULT '{}')
RETURNS TABLE (value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_cypher_rows(statement, params);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_cypher_runwrite(statement TEXT, params JSONB DEFAULT '{}')
RETURNS TABLE (value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_cypher_rows(statement, params);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_cypher_runschema(statement TEXT, params JSONB DEFAULT '{}')
RETURNS TABLE (value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_cypher_rows(statement, params);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_cypher_runmany(
    statement TEXT,
    params JSONB DEFAULT '{}',
    config JSONB DEFAULT '{}'
) RETURNS TABLE ("row" BIGINT, result JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    stmts      TEXT[];
    s          TEXT;
    r          JSONB;
    i          BIGINT;
    stats      JSONB;
    with_stats BOOLEAN;
    buf_rows   BIGINT[] := '{}';
    buf_res    JSONB[]  := '{}';
BEGIN
    with_stats := COALESCE((config ->> 'statistics')::BOOLEAN, true);
    stmts := regexp_split_to_array(COALESCE(statement, ''), ';[ \t]*\r?\n');
    BEGIN
        FOREACH s IN ARRAY stmts LOOP
            s := btrim(s, E' \t\r\n');
            s := regexp_replace(s, ';\s*$', '');
            CONTINUE WHEN s = '';
            i := 0;
            stats := NULL;
            FOR r IN SELECT * FROM pdb_cypher(s, params) LOOP
                IF jsonb_typeof(r) = 'object' AND r ? '_mutation_stats' THEN
                    stats := r;
                ELSE
                    buf_rows := buf_rows || i;
                    -- strip the Bolt column-order "" key (see _apoc_cypher_rows)
                    buf_res  := buf_res  || (r - ''::TEXT);
                    i := i + 1;
                END IF;
            END LOOP;
            IF with_stats THEN
                buf_rows := buf_rows || (-1)::BIGINT;
                buf_res  := buf_res  || jsonb_build_object(
                    'nodesCreated',         COALESCE((stats ->> 'nodes_created')::BIGINT, 0),
                    'nodesDeleted',         COALESCE((stats ->> 'nodes_deleted')::BIGINT, 0),
                    'labelsAdded',          COALESCE((stats ->> 'labels_added')::BIGINT, 0),
                    'labelsRemoved',        COALESCE((stats ->> 'labels_removed')::BIGINT, 0),
                    'propertiesSet',        COALESCE((stats ->> 'properties_set')::BIGINT, 0),
                    'relationshipsCreated', COALESCE((stats ->> 'relationships_created')::BIGINT, 0),
                    'relationshipsDeleted', COALESCE((stats ->> 'relationships_deleted')::BIGINT, 0),
                    'constraintsAdded',     0,
                    'constraintsRemoved',   0,
                    'indexesAdded',         0,
                    'indexesRemoved',       0,
                    'rows',                 i,
                    'time',                 0);
            END IF;
        END LOOP;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        -- APOC runMany swallows statement errors and yields nothing at all
        -- (a refusal, a cancel or a rollback raised above, as themselves)
        RETURN;
    END;
    RETURN QUERY SELECT u.r, u.j FROM unnest(buf_rows, buf_res) AS u(r, j);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- Read-only transaction mode is not enforceable from inside a SQL
-- function; for read statements behavior matches runMany exactly.
CREATE OR REPLACE FUNCTION apoc_cypher_runmanyreadonly(
    statement TEXT,
    params JSONB DEFAULT '{}',
    config JSONB DEFAULT '{}'
) RETURNS TABLE ("row" BIGINT, result JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc_cypher_runmany(statement, params, config);
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.cypher functions ----------

CREATE OR REPLACE FUNCTION apoc_cypher_runfirstcolumnsingle(statement TEXT, params JSONB DEFAULT '{}')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    r JSONB;
BEGIN
    SELECT v INTO r FROM _apoc_cypher_rows(statement, params) v LIMIT 1;
    IF r IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN r -> _apoc_cypher_first_key(r, statement);
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_cypher_runfirstcolumnmany(statement TEXT, params JSONB DEFAULT '{}')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    r   JSONB;
    k   TEXT := NULL;
    acc JSONB := '[]'::jsonb;
BEGIN
    FOR r IN SELECT * FROM _apoc_cypher_rows(statement, params) LOOP
        IF k IS NULL THEN
            k := _apoc_cypher_first_key(r, statement);
        END IF;
        acc := acc || jsonb_build_array(r -> k);
    END LOOP;
    RETURN acc;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.case ----------

CREATE OR REPLACE FUNCTION apoc_case(
    conditionals JSONB,
    elsequery TEXT DEFAULT '',
    params JSONB DEFAULT '{}'
) RETURNS TABLE (value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n      INTEGER;
    i      INTEGER := 0;
    cond   JSONB;
    chosen TEXT := NULL;
BEGIN
    IF conditionals IS NULL OR jsonb_typeof(conditionals) <> 'array' THEN
        RAISE EXCEPTION 'apoc.case: conditionals must be a list of alternating conditions and queries';
    END IF;
    n := jsonb_array_length(conditionals);
    WHILE i < n - 1 LOOP
        cond := conditionals -> i;
        IF cond IS NULL OR jsonb_typeof(cond) = 'null' THEN
            RAISE EXCEPTION 'apoc.case: condition at position % is null', i;
        END IF;
        IF jsonb_typeof(cond) <> 'boolean' THEN
            RAISE EXCEPTION 'apoc.case: condition at position % is not a boolean', i;
        END IF;
        IF cond = 'true'::jsonb THEN
            chosen := conditionals ->> (i + 1);
            EXIT;
        END IF;
        i := i + 2;
    END LOOP;
    IF chosen IS NULL THEN
        chosen := elsequery;
    END IF;
    IF chosen IS NULL OR btrim(chosen) = '' THEN
        RETURN QUERY SELECT '{}'::jsonb;
        RETURN;
    END IF;
    RETURN QUERY SELECT * FROM _apoc_cypher_rows(chosen, params);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.atomic ----------

-- Shared worker: lock the entity row, read the old value, compute the
-- new value for the requested operation, write it back, and return the
-- APOC YIELD tuple. A single row UPDATE is atomic under MVCC, so the
-- retryAttempts knob from APOC is unnecessary here.
CREATE OR REPLACE FUNCTION _apoc_atomic_exec(
    ent JSONB,
    prop TEXT,
    op TEXT,
    num NUMERIC DEFAULT NULL,
    str TEXT DEFAULT NULL,
    pos BIGINT DEFAULT NULL,
    val JSONB DEFAULT NULL,
    operation TEXT DEFAULT NULL
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_is_rel    BOOLEAN;
    v_id        BIGINT;
    v_props     JSONB;
    v_labels    TEXT[];
    v_from      BIGINT;
    v_to        BIGINT;
    v_etype     TEXT;
    v_old       JSONB;
    v_new       JSONB;
    v_base      JSONB;
    v_len       INTEGER;
    v_int       BOOLEAN;
    v_num       NUMERIC;
    v_row       JSONB;
    v_container JSONB;
BEGIN
    IF ent IS NULL OR jsonb_typeof(ent) <> 'object' OR ent ->> '_id' IS NULL THEN
        RAISE EXCEPTION 'apoc.atomic.%: container must be a node or relationship', op;
    END IF;
    v_is_rel := ent ? '_start';
    v_id := (ent ->> '_id')::BIGINT;
    IF v_is_rel THEN
        PERFORM 1 FROM pdb_edges_topology WHERE edge_id = v_id FOR UPDATE;
        SELECT e.properties, e.from_node, e.to_node, e.edge_type
          INTO v_props, v_from, v_to, v_etype
          FROM pdb_edges e WHERE e.edge_id = v_id;
    ELSE
        SELECT nd.properties, nd.node_labels
          INTO v_props, v_labels
          FROM pdb_nodes nd WHERE nd.node_id = v_id FOR UPDATE;
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'apoc.atomic.%: % with id % not found',
            op, CASE WHEN v_is_rel THEN 'relationship' ELSE 'node' END, v_id;
    END IF;
    v_props := COALESCE(v_props, '{}'::jsonb);
    v_old := v_props -> prop;

    IF op IN ('add', 'subtract') THEN
        IF v_old IS NULL THEN
            RAISE EXCEPTION 'No such property, ''%''.', prop;
        END IF;
        IF jsonb_typeof(v_old) <> 'number' THEN
            RAISE EXCEPTION 'apoc.atomic.%: property ''%'' is not a number', op, prop;
        END IF;
        -- Java typing: long op long stays long; any double makes a double
        v_int := (v_old::TEXT !~ '[.eE]') AND scale(num) = 0;
        v_num := (v_old::TEXT)::NUMERIC + CASE WHEN op = 'add' THEN num ELSE -num END;
        v_new := CASE WHEN v_int THEN to_jsonb(v_num::BIGINT)
                      ELSE _pdb_float_jsonb(v_num::FLOAT8) END;
    ELSIF op = 'concat' THEN
        IF v_old IS NULL THEN
            RAISE EXCEPTION 'No such property, ''%''.', prop;
        END IF;
        -- APOC yields oldValue.toString() and stores old.toString() + string
        v_old := to_jsonb(v_old #>> '{}');
        v_new := to_jsonb((v_old #>> '{}') || COALESCE(str, ''));
    ELSIF op = 'insert' THEN
        IF v_old IS NULL THEN
            RAISE EXCEPTION 'No such property, ''%''.', prop;
        END IF;
        IF pos IS NULL OR pos < 0 THEN
            RAISE EXCEPTION 'Position % is out of range', pos;
        END IF;
        v_base := CASE WHEN jsonb_typeof(v_old) = 'array' THEN v_old
                       ELSE jsonb_build_array(v_old) END;
        v_new := jsonb_insert(v_base, ARRAY[pos::TEXT], COALESCE(val, 'null'::jsonb), false);
    ELSIF op = 'remove' THEN
        IF v_old IS NULL THEN
            RAISE EXCEPTION 'No such property, ''%''.', prop;
        END IF;
        IF jsonb_typeof(v_old) <> 'array' THEN
            RAISE EXCEPTION 'apoc.atomic.remove: property ''%'' is not a list', prop;
        END IF;
        v_len := jsonb_array_length(v_old);
        IF pos IS NULL OR pos < 0 OR pos >= v_len THEN
            RAISE EXCEPTION 'Position % is out of range for array of length %', pos, v_len;
        END IF;
        v_new := v_old - pos::INTEGER;
    ELSIF op = 'update' THEN
        SELECT r INTO v_row
          FROM pdb_cypher('WITH $pdb_atomic_container AS n RETURN (' || operation || ') AS pdb_atomic_result',
                          jsonb_build_object('pdb_atomic_container', ent)) r
         LIMIT 1;
        v_new := v_row -> 'pdb_atomic_result';
    ELSE
        RAISE EXCEPTION 'apoc.atomic: unknown operation %', op;
    END IF;

    -- The property is written through apoc__crm_apply_props, the writers'
    -- one null-removing helper: an operation that yields null removes the
    -- property instead of storing a JSON null.
    v_new := COALESCE(v_new, 'null'::jsonb);
    IF v_is_rel THEN
        UPDATE pdb_edges e
           SET properties = apoc__crm_apply_props(e.properties, jsonb_build_object(prop, v_new))
         WHERE e.edge_id = v_id
        RETURNING e.properties INTO v_props;
        v_container := v_props || jsonb_build_object(
            '_id', v_id, '_start', v_from, '_end', v_to, '_type', v_etype);
    ELSE
        UPDATE pdb_nodes nd
           SET properties = apoc__crm_apply_props(nd.properties, jsonb_build_object(prop, v_new)),
               updated_at = now()
         WHERE nd.node_id = v_id
        RETURNING nd.properties INTO v_props;
        v_container := v_props || jsonb_build_object(
            '_id', v_id, '_labels', to_jsonb(COALESCE(v_labels, '{}'::TEXT[])));
    END IF;
    RETURN QUERY SELECT v_container, prop, v_old, v_new;
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_atomic_add(
    in_container JSONB, propertyname TEXT, number NUMERIC, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'add', number);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_atomic_subtract(
    in_container JSONB, propertyname TEXT, number NUMERIC, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'subtract', number);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_atomic_concat(
    in_container JSONB, propertyname TEXT, string TEXT, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'concat', NULL, string);
$$ LANGUAGE sql VOLATILE;

-- The inserted value is ANY in APOC. The Cypher CALL argument renderer
-- emits typed literals (integers as INTEGER, strings as unknown text,
-- booleans as BOOLEAN), so overloads are needed alongside the JSONB
-- form — same pattern as apoc_coll_set in 020_apoc_coll_map.sql.
CREATE OR REPLACE FUNCTION apoc_atomic_insert(
    in_container JSONB, propertyname TEXT, "position" BIGINT, val JSONB, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'insert', NULL, NULL, "position", val);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_atomic_insert(
    in_container JSONB, propertyname TEXT, "position" BIGINT, val NUMERIC, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'insert', NULL, NULL, "position",
                                    CASE WHEN scale(val) = 0 THEN to_jsonb(val::BIGINT) ELSE _pdb_float_jsonb(val::FLOAT8) END);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_atomic_insert(
    in_container JSONB, propertyname TEXT, "position" BIGINT, val TEXT, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'insert', NULL, NULL, "position", to_jsonb(val));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_atomic_insert(
    in_container JSONB, propertyname TEXT, "position" BIGINT, val BOOLEAN, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'insert', NULL, NULL, "position", to_jsonb(val));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_atomic_remove(
    in_container JSONB, propertyname TEXT, "position" BIGINT, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'remove', NULL, NULL, "position");
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_atomic_update(
    in_container JSONB, propertyname TEXT, operation TEXT, retryattempts BIGINT DEFAULT 5
) RETURNS TABLE (container JSONB, property TEXT, "oldValue" JSONB, "newValue" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM _apoc_atomic_exec(in_container, propertyname, 'update', NULL, NULL, NULL, NULL, operation);
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.text.phoneticDelta ----------

CREATE OR REPLACE FUNCTION apoc_text_phoneticdelta(text1 TEXT, text2 TEXT)
RETURNS TABLE (phonetic1 TEXT, phonetic2 TEXT, delta BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    p1 TEXT;
    p2 TEXT;
    d  BIGINT := 0;
    i  INTEGER;
BEGIN
    -- null input -> null code (APOC); '' -> '' (soundex of empty is empty)
    p1 := CASE WHEN text1 IS NULL THEN NULL ELSE COALESCE(soundex(text1), '') END;
    p2 := CASE WHEN text2 IS NULL THEN NULL ELSE COALESCE(soundex(text2), '') END;
    -- Apache Commons SoundexUtils.difference: positional match count
    IF p1 IS NOT NULL AND p2 IS NOT NULL THEN
        FOR i IN 1 .. LEAST(length(p1), length(p2)) LOOP
            IF substr(p1, i, 1) = substr(p2, i, 1) THEN
                d := d + 1;
            END IF;
        END LOOP;
    END IF;
    RETURN QUERY SELECT p1, p2, d;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ---------- apoc.math.regr ----------

CREATE OR REPLACE FUNCTION apoc_math_regr(label TEXT, property_y TEXT, property_x TEXT)
RETURNS TABLE ("r2" FLOAT8, "avgX" FLOAT8, "avgY" FLOAT8, slope FLOAT8)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Regression THROUGH THE ORIGIN, like APOC's SimpleRegression(false)
    SELECT CASE WHEN count(*) = 0 OR sum(t.x * t.x) = 0 OR sum(t.y * t.y) = 0
                THEN 'NaN'::FLOAT8
                ELSE (sum(t.x * t.y) * sum(t.x * t.y)) / (sum(t.x * t.x) * sum(t.y * t.y)) END,
           COALESCE(avg(t.x), 'NaN'::FLOAT8),
           COALESCE(avg(t.y), 'NaN'::FLOAT8),
           CASE WHEN count(*) = 0 OR sum(t.x * t.x) = 0
                THEN 'NaN'::FLOAT8
                ELSE sum(t.x * t.y) / sum(t.x * t.x) END
    FROM (
        SELECT (n.properties ->> property_x)::FLOAT8 AS x,
               (n.properties ->> property_y)::FLOAT8 AS y
        FROM apoc__graph_nodes n
        WHERE label = ANY(n.node_labels)
          AND jsonb_typeof(n.properties -> property_x) = 'number'
          AND jsonb_typeof(n.properties -> property_y) = 'number'
    ) t;
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.stats.degrees ----------

CREATE OR REPLACE FUNCTION apoc_stats_degrees(reltypes TEXT DEFAULT '')
RETURNS TABLE (
    type TEXT, direction TEXT, total BIGINT,
    p50 BIGINT, p75 BIGINT, p90 BIGINT, p95 BIGINT, p99 BIGINT, p999 BIGINT,
    max BIGINT, min BIGINT, mean FLOAT8
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    tok    TEXT;
    v_type TEXT;
    v_dir  TEXT;
    n_cnt  BIGINT;
BEGIN
    SELECT count(*) INTO n_cnt FROM apoc__graph_nodes;
    FOREACH tok IN ARRAY (
        CASE WHEN COALESCE(reltypes, '') = '' THEN ARRAY['']
             ELSE string_to_array(reltypes, '|') END) LOOP
        tok := btrim(tok);
        IF tok LIKE '<%' THEN
            v_dir := 'INCOMING';  v_type := substr(tok, 2);
        ELSIF tok LIKE '%>' THEN
            v_dir := 'OUTGOING';  v_type := left(tok, -1);
        ELSE
            v_dir := 'BOTH';      v_type := tok;
        END IF;
        v_type := NULLIF(btrim(v_type), '');
        RETURN QUERY
        WITH ends AS (
            SELECT e.from_node AS nid FROM apoc__graph_edges e
            WHERE (v_type IS NULL OR e.edge_type = v_type) AND v_dir IN ('OUTGOING', 'BOTH')
            UNION ALL
            SELECT e.to_node FROM apoc__graph_edges e
            WHERE (v_type IS NULL OR e.edge_type = v_type) AND v_dir IN ('INCOMING', 'BOTH')
        ), deg AS (
            SELECT COALESCE(d.c, 0)::BIGINT AS c
            FROM apoc__graph_nodes n
            LEFT JOIN (SELECT nid, count(*) AS c FROM ends GROUP BY nid) d
                   ON d.nid = n.node_id
        )
        SELECT v_type, v_dir,
               (SELECT count(*) FROM apoc__graph_edges e
                 WHERE v_type IS NULL OR e.edge_type = v_type),
               COALESCE(percentile_disc(0.5)   WITHIN GROUP (ORDER BY deg.c), 0),
               COALESCE(percentile_disc(0.75)  WITHIN GROUP (ORDER BY deg.c), 0),
               COALESCE(percentile_disc(0.9)   WITHIN GROUP (ORDER BY deg.c), 0),
               COALESCE(percentile_disc(0.95)  WITHIN GROUP (ORDER BY deg.c), 0),
               COALESCE(percentile_disc(0.99)  WITHIN GROUP (ORDER BY deg.c), 0),
               COALESCE(percentile_disc(0.999) WITHIN GROUP (ORDER BY deg.c), 0),
               COALESCE(max(deg.c), 0),
               COALESCE(min(deg.c), 0),
               CASE WHEN n_cnt = 0 THEN 0::FLOAT8
                    ELSE COALESCE(sum(deg.c), 0)::FLOAT8 / n_cnt END
        FROM deg;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.help ----------

-- Best-effort catalog listing of the apoc_* compatibility functions.
-- PostgreSQL folds identifiers to lower case, so the original APOC
-- camelCase is not recoverable, and doc text is not replicated.
CREATE OR REPLACE FUNCTION apoc_help(proc TEXT)
RETURNS TABLE (
    type TEXT, name TEXT, text TEXT, signature TEXT,
    roles JSONB, writes BOOLEAN, core BOOLEAN, "isDeprecated" BOOLEAN
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN p.proretset THEN 'procedure' ELSE 'function' END,
           replace(p.proname, '_', '.'),
           ''::TEXT,
           replace(p.proname, '_', '.') || '(' || pg_get_function_arguments(p.oid) || ')',
           NULL::JSONB,
           NULL::BOOLEAN,
           true,
           false
    FROM pg_proc p
    JOIN pg_namespace ns ON ns.oid = p.pronamespace
    WHERE ns.nspname = 'plexaridb'
      AND p.proname LIKE 'apoc\_%'
      AND replace(p.proname, '_', '.') ILIKE '%' || COALESCE(proc, '') || '%'
    ORDER BY 2;
$$ LANGUAGE sql STABLE;
