-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Compatibility Functions: apoc.coll.* / apoc.map.* / apoc.convert.*
-- ============================================================================
-- Implements the rest of APOC 5.15's function surface in these namespaces.
-- Semantics below were verified against Neo4j 5.15 + APOC 5.15, including
-- null handling, ordering guarantees and integer/float distinctions.
--
-- Cypher expression bridge notes (see cypher_func.c, the generic APOC
-- bridge, which calls apoc.ns.fn(...) as the SQL function apoc_ns_fn):
--   the bridge tries several renderings of the arguments.  Mode 0 renders
--   strings as text literals, numbers and booleans bare, and lists/maps as
--   ::jsonb literals; mode 3 is the same except that numbers and booleans
--   become jsonb too.  A string is a text literal in both.  Functions whose
--   ANY parameters may receive plain strings therefore get an extra TEXT
--   overload, since 'foo'::jsonb would not parse.
--
-- Java-equality nuance: APOC distinguishes Long from Double (1 != 1.0) and
-- stringifies via toString.  jsonb numeric comparison treats 1 = 1.0, so
-- dedup/grouping below compares the *canonical jsonb text* instead, which
-- preserves the int/float distinction exactly like Java.

-- ----------------------------------------------------------------------------
-- internal helpers (apoc__ prefix: not part of the public APOC surface)
-- ----------------------------------------------------------------------------

-- Single-value comparator used by apoc.coll.sortMaps / sortMulti.
-- APOC order: null/missing smallest, then number < string < boolean,
-- within-type natural compare (strings bytewise, like Java compareTo).
CREATE OR REPLACE FUNCTION apoc__val_cmp(a jsonb, b jsonb)
RETURNS integer
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ta text;
    tb text;
    ra int;
    rb int;
    an boolean := (a IS NULL OR jsonb_typeof(a) = 'null');
    bn boolean := (b IS NULL OR jsonb_typeof(b) = 'null');
BEGIN
    IF an AND bn THEN RETURN 0; END IF;
    IF an THEN RETURN -1; END IF;
    IF bn THEN RETURN 1; END IF;
    ta := jsonb_typeof(a);
    tb := jsonb_typeof(b);
    ra := CASE ta WHEN 'number' THEN 1 WHEN 'string' THEN 2
                  WHEN 'boolean' THEN 3 WHEN 'array' THEN 4 ELSE 5 END;
    rb := CASE tb WHEN 'number' THEN 1 WHEN 'string' THEN 2
                  WHEN 'boolean' THEN 3 WHEN 'array' THEN 4 ELSE 5 END;
    IF ra <> rb THEN
        RETURN sign(ra - rb)::int;
    END IF;
    IF ta = 'number' THEN
        RETURN sign((a::text)::numeric - (b::text)::numeric)::int;
    ELSIF ta = 'string' THEN
        IF (a #>> '{}') COLLATE "C" < (b #>> '{}') COLLATE "C" THEN RETURN -1;
        ELSIF (a #>> '{}') COLLATE "C" > (b #>> '{}') COLLATE "C" THEN RETURN 1;
        ELSE RETURN 0; END IF;
    ELSIF ta = 'boolean' THEN
        RETURN CASE WHEN a = b THEN 0 WHEN a = 'false'::jsonb THEN -1 ELSE 1 END;
    ELSE
        IF (a::text) COLLATE "C" < (b::text) COLLATE "C" THEN RETURN -1;
        ELSIF (a::text) COLLATE "C" > (b::text) COLLATE "C" THEN RETURN 1;
        ELSE RETURN 0; END IF;
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Multi-field map comparator: fields is a jsonb array of property names,
-- each optionally prefixed with '^' for ascending (default is DESCENDING,
-- matching APOC sortMaps / sortMulti).
CREATE OR REPLACE FUNCTION apoc__maps_cmp(a jsonb, b jsonb, fields jsonb)
RETURNS integer
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    f text;
    nm text;
    is_asc boolean;
    c int;
BEGIN
    FOR f IN SELECT el.value #>> '{}' FROM jsonb_array_elements(fields) el LOOP
        is_asc := left(f, 1) = '^';
        nm := CASE WHEN is_asc THEN substr(f, 2) ELSE f END;
        c := apoc__val_cmp(a -> nm, b -> nm);
        IF NOT is_asc THEN
            c := -c;
        END IF;
        IF c <> 0 THEN
            RETURN c;
        END IF;
    END LOOP;
    RETURN 0;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Stable insertion sort of a jsonb array of maps by apoc__maps_cmp.
CREATE OR REPLACE FUNCTION apoc__sortmaps_engine(lst jsonb, fields jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    arr jsonb[];
    n int;
    i int;
    j int;
    cur jsonb;
BEGIN
    arr := ARRAY(SELECT el.value FROM jsonb_array_elements(lst) el);
    n := coalesce(array_length(arr, 1), 0);
    i := 2;
    WHILE i <= n LOOP
        cur := arr[i];
        j := i - 1;
        WHILE j >= 1 AND apoc__maps_cmp(arr[j], cur, fields) > 0 LOOP
            arr[j + 1] := arr[j];
            j := j - 1;
        END LOOP;
        arr[j + 1] := cur;
        i := i + 1;
    END LOOP;
    RETURN coalesce((SELECT jsonb_agg(u.e ORDER BY u.o)
                     FROM unnest(arr) WITH ORDINALITY u(e, o)), '[]'::jsonb);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Recursive key removal (semantics of APOC removeKeys with recursive:true):
-- nested maps are cleaned recursively and dropped when they become empty;
-- list values keep non-map elements, clean map elements and drop the ones
-- that become empty; a list that becomes empty drops its key too.
CREATE OR REPLACE FUNCTION apoc__map_removekeys_rec(m jsonb, ks jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res jsonb := m;
    k text;
    r record;
    sub jsonb;
BEGIN
    FOR k IN SELECT el.value #>> '{}' FROM jsonb_array_elements(ks) el LOOP
        res := res - k;
    END LOOP;
    FOR r IN SELECT e.key AS ekey, e.value AS eval FROM jsonb_each(res) e LOOP
        IF jsonb_typeof(r.eval) = 'object' THEN
            sub := apoc__map_removekeys_rec(r.eval, ks);
            IF sub = '{}'::jsonb THEN
                res := res - r.ekey;
            ELSE
                res := jsonb_set(res, ARRAY[r.ekey], sub);
            END IF;
        ELSIF jsonb_typeof(r.eval) = 'array' THEN
            sub := coalesce(
                (SELECT jsonb_agg(CASE WHEN jsonb_typeof(el.value) = 'object'
                                       THEN apoc__map_removekeys_rec(el.value, ks)
                                       ELSE el.value END ORDER BY el.ord)
                 FROM jsonb_array_elements(r.eval) WITH ORDINALITY el(value, ord)
                 WHERE jsonb_typeof(el.value) <> 'object'
                    OR apoc__map_removekeys_rec(el.value, ks) <> '{}'::jsonb),
                '[]'::jsonb);
            IF sub = '[]'::jsonb THEN
                res := res - r.ekey;
            ELSE
                res := jsonb_set(res, ARRAY[r.ekey], sub);
            END IF;
        END IF;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Tree visitor for apoc.map.updateTree: merge matching data entry into the
-- node first (last matching data entry wins, like HashMap#put), then visit
-- nested maps and lists-of-maps.
CREATE OR REPLACE FUNCTION apoc__updatetree_visit(node jsonb, k text, dat jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    m jsonb := node;
    idv jsonb;
    e jsonb;
    found jsonb := NULL;
    r record;
BEGIN
    idv := m -> k;
    IF idv IS NOT NULL THEN
        FOR e IN SELECT el.value FROM jsonb_array_elements(dat) el LOOP
            IF (e -> 0) = idv THEN
                found := e -> 1;
            END IF;
        END LOOP;
        IF found IS NOT NULL THEN
            m := m || found;
        END IF;
    END IF;
    FOR r IN SELECT je.key AS ekey, je.value AS eval FROM jsonb_each(m) je LOOP
        IF jsonb_typeof(r.eval) = 'object' THEN
            m := jsonb_set(m, ARRAY[r.ekey], apoc__updatetree_visit(r.eval, k, dat));
        ELSIF jsonb_typeof(r.eval) = 'array' THEN
            m := jsonb_set(m, ARRAY[r.ekey], coalesce(
                (SELECT jsonb_agg(CASE WHEN jsonb_typeof(el.value) = 'object'
                                       THEN apoc__updatetree_visit(el.value, k, dat)
                                       ELSE el.value END ORDER BY el.ord)
                 FROM jsonb_array_elements(r.eval) WITH ORDINALITY el(value, ord)),
                '[]'::jsonb));
        END IF;
    END LOOP;
    RETURN m;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Compact (no-spaces) JSON serializer with naturally ordered object keys,
-- matching APOC's Jackson output for apoc.convert.toSortedJsonMap.
CREATE OR REPLACE FUNCTION apoc__compact_json(j jsonb)
RETURNS text
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    t text;
BEGIN
    IF j IS NULL THEN
        RETURN 'null';
    END IF;
    t := jsonb_typeof(j);
    IF t = 'object' THEN
        RETURN '{' || coalesce(
            (SELECT string_agg(to_jsonb(e.key)::text || ':' || apoc__compact_json(e.value),
                               ',' ORDER BY e.key COLLATE "C")
             FROM jsonb_each(j) e), '') || '}';
    ELSIF t = 'array' THEN
        RETURN '[' || coalesce(
            (SELECT string_agg(apoc__compact_json(el.value), ',' ORDER BY el.ord)
             FROM jsonb_array_elements(j) WITH ORDINALITY el(value, ord)), '') || ']';
    ELSE
        RETURN j::text;
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ----------------------------------------------------------------------------
-- apoc.coll.*
-- ----------------------------------------------------------------------------

-- apoc.coll.combinations(coll, minSelect, maxSelect = -1)
-- Returns all selections of minSelect..maxSelect elements; sizes ascending,
-- combinations within a size in colexicographic order (verified vs APOC).
-- Empty result when coll null/empty, minSelect < 1, minSelect > size,
-- maxSelect > size or maxSelect < minSelect.
CREATE OR REPLACE FUNCTION apoc_coll_combinations(coll jsonb, minselect bigint, maxselect bigint DEFAULT -1)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n int;
    mn int;
    mx int;
    res jsonb;
BEGIN
    IF coll IS NULL OR jsonb_typeof(coll) <> 'array' THEN
        RETURN '[]'::jsonb;
    END IF;
    n := jsonb_array_length(coll);
    mn := minselect;
    mx := CASE WHEN maxselect = -1 THEN minselect ELSE maxselect END;
    IF n = 0 OR mn < 1 OR mn > n OR mx > n OR mx < mn THEN
        RETURN '[]'::jsonb;
    END IF;
    WITH RECURSIVE elems AS (
        SELECT t.value AS val, (t.ord - 1)::int AS idx
        FROM jsonb_array_elements(coll) WITH ORDINALITY t(value, ord)
    ),
    combos(idxs, k) AS (
        SELECT ARRAY[e.idx], 1 FROM elems e
        UNION ALL
        SELECT c.idxs || e.idx, c.k + 1
        FROM combos c JOIN elems e ON e.idx > c.idxs[array_length(c.idxs, 1)]
        WHERE c.k < mx
    )
    SELECT coalesce(jsonb_agg(s.combo ORDER BY s.k, s.rev), '[]'::jsonb) INTO res
    FROM (
        SELECT c.k,
               (SELECT jsonb_agg(el.val ORDER BY t.o)
                FROM unnest(c.idxs) WITH ORDINALITY t(ix, o)
                JOIN elems el ON el.idx = t.ix) AS combo,
               (SELECT array_agg(t2.ix ORDER BY t2.o DESC)
                FROM unnest(c.idxs) WITH ORDINALITY t2(ix, o)) AS rev
        FROM combos c
        WHERE c.k >= mn
    ) s;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.coll.containsAllSorted(coll1, coll2): false when either side null;
-- true for empty coll2.
CREATE OR REPLACE FUNCTION apoc_coll_containsallsorted(coll1 jsonb, coll2 jsonb)
RETURNS boolean
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- As apoc_coll_containsall: the order is not relied on.
    SELECT CASE
        WHEN coll1 IS NULL OR coll2 IS NULL THEN false
        ELSE NOT EXISTS (
            SELECT 1 FROM jsonb_array_elements(coll2) AS b
            WHERE b = 'null'::jsonb
               OR b NOT IN (SELECT a FROM jsonb_array_elements(coll1) AS a))
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.containsDuplicates(coll): false for null/empty.
CREATE OR REPLACE FUNCTION apoc_coll_containsduplicates(coll jsonb)
RETURNS boolean
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN coll IS NULL OR jsonb_typeof(coll) <> 'array' THEN false
        ELSE (SELECT count(*) <> count(DISTINCT e.value)
              FROM jsonb_array_elements(coll) e)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.different(coll): true iff all elements distinct; false for null,
-- true for empty.
CREATE OR REPLACE FUNCTION apoc_coll_different(coll jsonb)
RETURNS boolean
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN coll IS NULL OR jsonb_typeof(coll) <> 'array' THEN false
        ELSE (SELECT count(*) = count(DISTINCT e.value)
              FROM jsonb_array_elements(coll) e)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.dropDuplicateNeighbors(list): removes an element equal to its
-- predecessor; the comparison seed is null, so leading nulls are dropped
-- (verified: [null,1,1] -> [1], [1,null,null,2] -> [1,null,2]).
-- Long/Double are distinct ([1,1.0,2] -> [1,1.0,2]).
CREATE OR REPLACE FUNCTION apoc_coll_dropduplicateneighbors(lst jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    prev jsonb := 'null'::jsonb;
    e jsonb;
    res jsonb := '[]'::jsonb;
BEGIN
    IF lst IS NULL THEN
        RETURN NULL;
    END IF;
    FOR e IN SELECT el.value FROM jsonb_array_elements(lst) el LOOP
        IF e <> prev THEN
            res := res || jsonb_build_array(e);
        END IF;
        prev := e;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.coll.duplicatesWithCount(coll): [{count, item}] ordered by first
-- occurrence; [] for null/empty.
CREATE OR REPLACE FUNCTION apoc_coll_duplicateswithcount(coll jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN coll IS NULL OR jsonb_typeof(coll) <> 'array' THEN '[]'::jsonb
        ELSE coalesce(
            (SELECT jsonb_agg(jsonb_build_object('count', s.c, 'item', s.item) ORDER BY s.fo)
             FROM (SELECT count(*) AS c, min(e.ord) AS fo,
                          (array_agg(e.value ORDER BY e.ord))[1] AS item
                   FROM jsonb_array_elements(coll) WITH ORDINALITY e(value, ord)
                   GROUP BY e.value
                   HAVING count(*) > 1) s), '[]'::jsonb)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.fill(items, count): list with count copies of the string;
-- negative count raises (APOC throws), null count yields null.
CREATE OR REPLACE FUNCTION apoc_coll_fill(items text, cnt bigint)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF cnt IS NULL THEN
        RETURN NULL;
    END IF;
    IF cnt < 0 THEN
        RAISE EXCEPTION 'apoc.coll.fill: invalid number of items %', cnt;
    END IF;
    RETURN coalesce(
        (SELECT jsonb_agg(coalesce(to_jsonb(items), 'null'::jsonb))
         FROM generate_series(1, cnt)), '[]'::jsonb);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.coll.frequenciesAsMap(coll): {item-as-string: count}; {} for null.
-- Keys use the Java toString form: strings unquoted, 1 vs 1.0 distinct,
-- lists as '[1, 2]' (canonical jsonb text matches Java List#toString).
CREATE OR REPLACE FUNCTION apoc_coll_frequenciesasmap(coll jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Each value's count, keyed by the text of the first of its value.
    SELECT coalesce(
        (SELECT jsonb_object_agg(CASE WHEN jsonb_typeof(s.item) = 'string'
                                      THEN s.item #>> '{}'
                                      ELSE s.item::text END, s.cnt)
         FROM (SELECT (array_agg(e.value ORDER BY e.ord))[1] AS item,
                      count(*) AS cnt
               FROM jsonb_array_elements(coll) WITH ORDINALITY e(value, ord)
               GROUP BY e.value) s), '{}'::jsonb);
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.insertAll(coll, index, values): null coll -> null, null values
-- or out-of-range index -> coll unchanged; index == size appends.
CREATE OR REPLACE FUNCTION apoc_coll_insertall(coll jsonb, idx bigint, vals jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n int;
BEGIN
    IF coll IS NULL THEN
        RETURN NULL;
    END IF;
    IF vals IS NULL OR jsonb_typeof(coll) <> 'array' THEN
        RETURN coll;
    END IF;
    n := jsonb_array_length(coll);
    IF idx < 0 OR idx > n THEN
        RETURN coll;
    END IF;
    RETURN (SELECT coalesce(jsonb_agg(s.v ORDER BY s.b, s.o), '[]'::jsonb)
            FROM (
                SELECT t.value AS v, 0 AS b, t.ord AS o
                FROM jsonb_array_elements(coll) WITH ORDINALITY t(value, ord)
                WHERE t.ord <= idx
                UNION ALL
                SELECT t.value, 1, t.ord
                FROM jsonb_array_elements(vals) WITH ORDINALITY t(value, ord)
                UNION ALL
                SELECT t.value, 2, t.ord
                FROM jsonb_array_elements(coll) WITH ORDINALITY t(value, ord)
                WHERE t.ord > idx
            ) s);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.coll.isEqualCollection(coll, values): multiset equality;
-- null,null -> true; one null -> false.
CREATE OR REPLACE FUNCTION apoc_coll_isequalcollection(coll jsonb, vals jsonb)
RETURNS boolean
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN coll IS NULL AND vals IS NULL THEN true
        WHEN coll IS NULL OR vals IS NULL THEN false
        ELSE NOT EXISTS (
            SELECT 1
            FROM (SELECT e.value AS v, count(*) AS c
                  FROM jsonb_array_elements(coll) e GROUP BY 1) a
            FULL JOIN (SELECT e.value AS v, count(*) AS c
                       FROM jsonb_array_elements(vals) e GROUP BY 1) b USING (v)
            WHERE a.c IS DISTINCT FROM b.c)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.pairsMin(list): adjacent pairs without the trailing
-- [last, null] pair of apoc.coll.pairs; null -> null.
CREATE OR REPLACE FUNCTION apoc_coll_pairsmin(lst jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN lst IS NULL THEN NULL
        ELSE coalesce(
            (SELECT jsonb_agg(jsonb_build_array(s.value, s.nxt) ORDER BY s.ord)
             FROM (SELECT e.value, e.ord,
                          lead(e.value) OVER (ORDER BY e.ord) AS nxt
                   FROM jsonb_array_elements(lst) WITH ORDINALITY e(value, ord)) s
             WHERE s.nxt IS NOT NULL), '[]'::jsonb)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.runningTotal(list): prefix sums; integer accumulation until the
-- first float, float afterwards; null/empty -> null; non-number raises.
CREATE OR REPLACE FUNCTION apoc_coll_runningtotal(lst jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    acc numeric := 0;
    isf boolean := false;
    e jsonb;
    res jsonb := '[]'::jsonb;
BEGIN
    IF lst IS NULL OR jsonb_typeof(lst) <> 'array' OR jsonb_array_length(lst) = 0 THEN
        RETURN NULL;
    END IF;
    FOR e IN SELECT el.value FROM jsonb_array_elements(lst) el LOOP
        IF jsonb_typeof(e) <> 'number' THEN
            RAISE EXCEPTION 'apoc.coll.runningTotal: list must contain only numbers, got %', e;
        END IF;
        isf := isf OR (e::text ~ '[.eE]');
        acc := acc + (e::text)::numeric;
        res := res || jsonb_build_array(
            CASE WHEN isf THEN _pdb_float_jsonb(acc::float8) ELSE to_jsonb(acc::bigint) END);
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.coll.set(coll, index, value): null coll -> null; null value or
-- out-of-range index -> coll unchanged.
CREATE OR REPLACE FUNCTION apoc_coll_set(coll jsonb, idx bigint, val jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF coll IS NULL THEN
        RETURN NULL;
    END IF;
    IF val IS NULL OR jsonb_typeof(coll) <> 'array'
       OR idx < 0 OR idx >= jsonb_array_length(coll) THEN
        RETURN coll;
    END IF;
    RETURN jsonb_set(coll, ARRAY[idx::text], val, false);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Text overload: the Cypher bridge renders plain string values as text.
CREATE OR REPLACE FUNCTION apoc_coll_set(coll jsonb, idx bigint, val text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN coll IS NULL THEN NULL
        WHEN val IS NULL THEN coll
        ELSE apoc_coll_set(coll, idx, to_jsonb(val))
    END;
$$ LANGUAGE sql IMMUTABLE;

-- Numeric / boolean overloads: with a numeric value the bridge renders both
-- index and value as bare literals (mode 0) or both as jsonb (mode 3), so a
-- (jsonb, bigint, jsonb) signature is unreachable; numeric keeps the
-- int/float rendering of the literal intact.
CREATE OR REPLACE FUNCTION apoc_coll_set(coll jsonb, idx bigint, val numeric)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN coll IS NULL THEN NULL
        WHEN val IS NULL THEN coll
        ELSE apoc_coll_set(coll, idx, to_jsonb(val))
    END;
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_coll_set(coll jsonb, idx bigint, val boolean)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN coll IS NULL THEN NULL
        WHEN val IS NULL THEN coll
        ELSE apoc_coll_set(coll, idx, to_jsonb(val))
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.sortMaps(list, prop): sorts DESCENDING by prop ('^' prefix for
-- ascending); null/missing values sort smallest; null list -> [].
CREATE OR REPLACE FUNCTION apoc_coll_sortmaps(lst jsonb, prop text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN lst IS NULL OR jsonb_typeof(lst) <> 'array' THEN '[]'::jsonb
        ELSE apoc__sortmaps_engine(lst, jsonb_build_array(prop))
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.sortMulti(coll, orderFields = [], limit = -1, skip = 0):
-- multi-field descending sort ('^' prefix ascending), then skip/limit.
-- Null coll raises, as APOC's NullPointerException (NPE) does.
CREATE OR REPLACE FUNCTION apoc_coll_sortmulti(coll jsonb, orderfields jsonb DEFAULT '[]'::jsonb,
                                               lmt bigint DEFAULT -1, skp bigint DEFAULT 0)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    sorted jsonb;
BEGIN
    IF coll IS NULL THEN
        RAISE EXCEPTION 'apoc.coll.sortMulti: cannot sort null collection';
    END IF;
    sorted := apoc__sortmaps_engine(coll, coalesce(orderfields, '[]'::jsonb));
    RETURN (SELECT coalesce(jsonb_agg(e.value ORDER BY e.ord), '[]'::jsonb)
            FROM jsonb_array_elements(sorted) WITH ORDINALITY e(value, ord)
            WHERE e.ord > skp AND (lmt < 0 OR e.ord <= skp + lmt));
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.coll.sumLongs(coll): sum of longValue() (truncation toward zero:
-- 1.7 -> 1, -2.5 -> -2); [] -> 0; null -> null; non-number raises.
CREATE OR REPLACE FUNCTION apoc_coll_sumlongs(coll jsonb)
RETURNS bigint
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN coll IS NULL THEN NULL
        ELSE coalesce(
            (SELECT sum(trunc((e.value::text)::numeric))::bigint
             FROM jsonb_array_elements(coll) e), 0)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.unionAll(list1, list2): concatenation with duplicates; a null
-- side acts as empty, both null -> null.
CREATE OR REPLACE FUNCTION apoc_coll_unionall(list1 jsonb, list2 jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN list1 IS NULL AND list2 IS NULL THEN NULL
        ELSE coalesce(list1, '[]'::jsonb) || coalesce(list2, '[]'::jsonb)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.randomItems(coll, itemCount, allowRepick = false):
-- nondeterministic by nature, hence VOLATILE.  null coll / count <= 0 -> [];
-- without repick, count >= size returns the whole list.
CREATE OR REPLACE FUNCTION apoc_coll_randomitems(coll jsonb, itemcount bigint,
                                                 allowrepick boolean DEFAULT false)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n int;
BEGIN
    IF coll IS NULL OR jsonb_typeof(coll) <> 'array' OR itemcount IS NULL OR itemcount <= 0 THEN
        RETURN '[]'::jsonb;
    END IF;
    n := jsonb_array_length(coll);
    IF n = 0 THEN
        RETURN '[]'::jsonb;
    END IF;
    IF NOT allowrepick AND itemcount >= n THEN
        RETURN coll;
    END IF;
    IF allowrepick THEN
        RETURN (SELECT jsonb_agg(coll -> least(floor(random() * n)::int, n - 1))
                FROM generate_series(1, itemcount));
    END IF;
    RETURN (SELECT coalesce(jsonb_agg(s.value), '[]'::jsonb)
            FROM (SELECT e.value FROM jsonb_array_elements(coll) e
                  ORDER BY random() LIMIT itemcount) s);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ----------------------------------------------------------------------------
-- apoc.map.*
-- ----------------------------------------------------------------------------
-- NOTE: apoc.map.clean is defined in 007_apoc.sql with the same
-- (jsonb, jsonb, jsonb) signature, so it is not redefined here.  Like
-- APOC's, it drops entries whose value is null.

-- apoc.map.flatten(map, delimiter = '.'): recursively flattens nested maps
-- into delimiter-joined keys; lists are kept as values; nested empty maps
-- vanish; null map raises (APOC NPE).
CREATE OR REPLACE FUNCTION apoc_map_flatten(m jsonb, delimiter text DEFAULT '.')
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF m IS NULL OR jsonb_typeof(m) <> 'object' THEN
        RAISE EXCEPTION 'apoc.map.flatten: map must be a non-null map';
    END IF;
    RETURN (
        WITH RECURSIVE f(k, v) AS (
            SELECT e.key, e.value FROM jsonb_each(m) e
            UNION ALL
            SELECT f.k || coalesce(delimiter, '.') || e.key, e.value
            FROM f, jsonb_each(f.v) e
            WHERE jsonb_typeof(f.v) = 'object'
        )
        SELECT coalesce(jsonb_object_agg(f.k, f.v), '{}'::jsonb)
        FROM f WHERE jsonb_typeof(f.v) <> 'object');
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.map.get(map, key, value = null, fail = true): returns map[key] when
-- the key exists (even if its value is null); otherwise raises when fail
-- and no default was given, else returns the default.  Null map raises.
CREATE OR REPLACE FUNCTION apoc_map_get(m jsonb, k text, dflt jsonb DEFAULT NULL,
                                        fail boolean DEFAULT true)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF m IS NULL THEN
        RAISE EXCEPTION 'apoc.map.get: map is null';
    END IF;
    IF m ? k THEN
        RETURN m -> k;
    END IF;
    IF fail AND dflt IS NULL THEN
        RAISE EXCEPTION 'apoc.map.get: key % is not one of the existing keys %',
            k, (SELECT coalesce(string_agg(ks, ', '), '') FROM jsonb_object_keys(m) ks);
    END IF;
    RETURN dflt;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Text overloads for plain-string defaults coming through the bridge.
CREATE OR REPLACE FUNCTION apoc_map_get(m jsonb, k text, dflt text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT apoc_map_get(m, k,
        CASE WHEN dflt IS NULL THEN NULL::jsonb ELSE to_jsonb(dflt) END, true);
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_map_get(m jsonb, k text, dflt text, fail boolean)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT apoc_map_get(m, k,
        CASE WHEN dflt IS NULL THEN NULL::jsonb ELSE to_jsonb(dflt) END, fail);
$$ LANGUAGE sql IMMUTABLE;

-- Numeric / boolean default overloads: a numeric default combined with an
-- explicit boolean `fail` defeats both bridge render modes (mode 0 leaves
-- the number bare, mode 3 turns the boolean into jsonb), so the
-- (jsonb, text, jsonb, boolean) signature is unreachable for that shape.
CREATE OR REPLACE FUNCTION apoc_map_get(m jsonb, k text, dflt numeric, fail boolean)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT apoc_map_get(m, k,
        CASE WHEN dflt IS NULL THEN NULL::jsonb ELSE to_jsonb(dflt) END, fail);
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_map_get(m jsonb, k text, dflt boolean, fail boolean)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT apoc_map_get(m, k,
        CASE WHEN dflt IS NULL THEN NULL::jsonb ELSE to_jsonb(dflt) END, fail);
$$ LANGUAGE sql IMMUTABLE;

-- apoc.map.mergeList(maps): left-to-right merge, later maps win;
-- [] -> {}; null raises (APOC NPE).
CREATE OR REPLACE FUNCTION apoc_map_mergelist(maps jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res jsonb := '{}'::jsonb;
    e jsonb;
BEGIN
    IF maps IS NULL THEN
        RAISE EXCEPTION 'apoc.map.mergeList: maps is null';
    END IF;
    FOR e IN SELECT el.value FROM jsonb_array_elements(maps) el LOOP
        res := res || e;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.map.mget(map, keys, values = [], fail = true): list of map[key] per
-- key; missing keys take the positional default from values; raises when
-- fail and the positional default is null/absent.  Null map -> null.
CREATE OR REPLACE FUNCTION apoc_map_mget(m jsonb, ks jsonb, vals jsonb DEFAULT '[]'::jsonb,
                                         fail boolean DEFAULT true)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res jsonb := '[]'::jsonb;
    r record;
    dv jsonb;
BEGIN
    IF m IS NULL THEN
        RETURN NULL;
    END IF;
    FOR r IN SELECT el.value #>> '{}' AS k, el.ord AS i
             FROM jsonb_array_elements(ks) WITH ORDINALITY el(value, ord) LOOP
        IF m ? r.k THEN
            res := res || jsonb_build_array(m -> r.k);
        ELSE
            dv := CASE WHEN vals IS NULL THEN NULL ELSE vals -> (r.i - 1)::int END;
            IF fail AND (dv IS NULL OR jsonb_typeof(dv) = 'null') THEN
                RAISE EXCEPTION 'apoc.map.mget: key % is not one of the existing keys %',
                    r.k, (SELECT coalesce(string_agg(kk, ', '), '') FROM jsonb_object_keys(m) kk);
            END IF;
            res := res || jsonb_build_array(coalesce(dv, 'null'::jsonb));
        END IF;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.map.removeKey(map, key, config = {}): removes the key; when the map
-- does not contain the key at top level, returns it UNCHANGED (no recursion
-- happens, verified vs APOC).  With {recursive:true} nested maps / lists of
-- maps are cleaned and entries that become empty are dropped entirely.
CREATE OR REPLACE FUNCTION apoc_map_removekey(m jsonb, k text, config jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF m IS NULL THEN
        RAISE EXCEPTION 'apoc.map.removeKey: map is null';
    END IF;
    IF NOT (m ? k) THEN
        RETURN m;
    END IF;
    IF coalesce((coalesce(config, '{}'::jsonb) ->> 'recursive')::boolean, false) THEN
        RETURN apoc__map_removekeys_rec(m, jsonb_build_array(k));
    END IF;
    RETURN m - k;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.map.setEntry(map, key, value): null map acts as {}; a null value is
-- stored as JSON null (unlike apoc.coll.set, verified).
CREATE OR REPLACE FUNCTION apoc_map_setentry(m jsonb, k text, val jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(m, '{}'::jsonb) || jsonb_build_object(k, val);
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_map_setentry(m jsonb, k text, val text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(m, '{}'::jsonb) || jsonb_build_object(k, val);
$$ LANGUAGE sql IMMUTABLE;

-- apoc.map.setLists(map, keys, values): pairwise set; null map acts as {};
-- mismatched lengths raise (APOC RuntimeException).
CREATE OR REPLACE FUNCTION apoc_map_setlists(m jsonb, ks jsonb, vals jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF ks IS NULL OR vals IS NULL
       OR jsonb_array_length(ks) <> jsonb_array_length(vals) THEN
        RAISE EXCEPTION 'apoc.map.setLists: keys and values must have the same size';
    END IF;
    RETURN coalesce(m, '{}'::jsonb) || coalesce(
        (SELECT jsonb_object_agg(k.value #>> '{}', v.value)
         FROM jsonb_array_elements(ks) WITH ORDINALITY k(value, ord)
         JOIN jsonb_array_elements(vals) WITH ORDINALITY v(value, ord)
           ON k.ord = v.ord), '{}'::jsonb);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.map.setPairs(map, pairs): set from [[key, value], ...]; null map
-- acts as {}.
CREATE OR REPLACE FUNCTION apoc_map_setpairs(m jsonb, pairs jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(m, '{}'::jsonb) || coalesce(
        (SELECT jsonb_object_agg(p.value ->> 0, p.value -> 1)
         FROM jsonb_array_elements(pairs) p), '{}'::jsonb);
$$ LANGUAGE sql IMMUTABLE;

-- apoc.map.setValues(map, pairs): set from a flat alternating list
-- [k1, v1, k2, v2, ...]; odd length raises (APOC NoSuchElementException).
CREATE OR REPLACE FUNCTION apoc_map_setvalues(m jsonb, pairs jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n int;
    i int;
    res jsonb;
BEGIN
    IF pairs IS NULL THEN
        RAISE EXCEPTION 'apoc.map.setValues: pairs is null';
    END IF;
    n := jsonb_array_length(pairs);
    IF n % 2 <> 0 THEN
        RAISE EXCEPTION 'apoc.map.setValues: odd number of elements in pairs list';
    END IF;
    res := coalesce(m, '{}'::jsonb);
    i := 0;
    WHILE i < n LOOP
        res := res || jsonb_build_object(pairs ->> i, pairs -> (i + 1));
        i := i + 2;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.map.submap(map, keys, values = [], fail = true): map restricted to
-- keys; missing keys take the positional default from values; raises when
-- fail and the positional default is null/absent.  Null map -> null.
CREATE OR REPLACE FUNCTION apoc_map_submap(m jsonb, ks jsonb, vals jsonb DEFAULT '[]'::jsonb,
                                           fail boolean DEFAULT true)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res jsonb := '{}'::jsonb;
    r record;
    dv jsonb;
BEGIN
    IF m IS NULL THEN
        RETURN NULL;
    END IF;
    FOR r IN SELECT el.value #>> '{}' AS k, el.ord AS i
             FROM jsonb_array_elements(ks) WITH ORDINALITY el(value, ord) LOOP
        IF m ? r.k THEN
            res := res || jsonb_build_object(r.k, m -> r.k);
        ELSE
            dv := CASE WHEN vals IS NULL THEN NULL ELSE vals -> (r.i - 1)::int END;
            IF fail AND (dv IS NULL OR jsonb_typeof(dv) = 'null') THEN
                RAISE EXCEPTION 'apoc.map.submap: key % is not one of the existing keys %',
                    r.k, (SELECT coalesce(string_agg(kk, ', '), '') FROM jsonb_object_keys(m) kk);
            END IF;
            res := res || jsonb_build_object(r.k, coalesce(dv, 'null'::jsonb));
        END IF;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.map.unflatten(map, delimiter = '.'): inverse of flatten; null map
-- raises (APOC NPE).
CREATE OR REPLACE FUNCTION apoc_map_unflatten(m jsonb, delimiter text DEFAULT '.')
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res jsonb := '{}'::jsonb;
    r record;
    pth text[];
    i int;
BEGIN
    IF m IS NULL THEN
        RAISE EXCEPTION 'apoc.map.unflatten: map is null';
    END IF;
    FOR r IN SELECT e.key AS k, e.value AS v FROM jsonb_each(m) e LOOP
        pth := string_to_array(r.k, coalesce(delimiter, '.'));
        i := 1;
        WHILE i < array_length(pth, 1) LOOP
            IF res #> pth[1:i] IS NULL OR jsonb_typeof(res #> pth[1:i]) <> 'object' THEN
                res := jsonb_set(res, pth[1:i], '{}'::jsonb, true);
            END IF;
            i := i + 1;
        END LOOP;
        res := jsonb_set(res, pth, r.v, true);
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.map.updateTree(tree, key, data): merges data entries [[id, map], ...]
-- into every nested map whose `key` equals the id; null tree raises.
CREATE OR REPLACE FUNCTION apoc_map_updatetree(tree jsonb, k text, dat jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF tree IS NULL THEN
        RAISE EXCEPTION 'apoc.map.updateTree: tree is null';
    END IF;
    RETURN apoc__updatetree_visit(tree, k, coalesce(dat, '[]'::jsonb));
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ----------------------------------------------------------------------------
-- apoc.convert.* (scalar conversions; toNode/toRelationship are out of scope)
-- ----------------------------------------------------------------------------

-- apoc.convert.toList(value): list passthrough, anything else wrapped in a
-- singleton list; null -> null.
CREATE OR REPLACE FUNCTION apoc_convert_tolist(val jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN jsonb_typeof(val) = 'array' THEN val
                ELSE jsonb_build_array(val) END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_convert_tolist(val text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_array(to_jsonb(val));
$$ LANGUAGE sql IMMUTABLE STRICT;

-- apoc.convert.toMap(value): a map passes through, a node or relationship
-- gives its user properties (pdb_entity_user_props), anything else -> null.
CREATE OR REPLACE FUNCTION apoc_convert_tomap(val jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN jsonb_typeof(val) = 'object' THEN pdb_entity_user_props(val) ELSE NULL END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_convert_tomap(val text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT NULL::jsonb;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- apoc.convert.toSet(value): list deduplicated preserving first occurrence
-- (Long/Double distinct, like Java LinkedHashSet); non-list wrapped in a
-- singleton list; null -> null.
CREATE OR REPLACE FUNCTION apoc_convert_toset(val jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN jsonb_typeof(val) <> 'array' THEN jsonb_build_array(val)
        ELSE coalesce(
            (SELECT jsonb_agg(s.item ORDER BY s.fo)
             FROM (SELECT min(e.ord) AS fo,
                          (array_agg(e.value ORDER BY e.ord))[1] AS item
                   FROM jsonb_array_elements(val) WITH ORDINALITY e(value, ord)
                   GROUP BY e.value::text) s), '[]'::jsonb)
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_convert_toset(val text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_array(to_jsonb(val));
$$ LANGUAGE sql IMMUTABLE STRICT;

-- apoc.convert.toSortedJsonMap(value, ignoreCase = true): compact JSON text
-- with keys sorted (case-insensitively by default; case-insensitive key
-- collisions keep the first key name with the last value, like
-- TreeMap(CASE_INSENSITIVE_ORDER).putAll).  Null / non-map raises.
CREATE OR REPLACE FUNCTION apoc_convert_tosortedjsonmap(val jsonb, ignorecase boolean DEFAULT true)
RETURNS text
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res text;
BEGIN
    IF val IS NULL OR jsonb_typeof(val) <> 'object' THEN
        RAISE EXCEPTION 'apoc.convert.toSortedJsonMap: value must be a non-null map';
    END IF;
    IF NOT ignorecase THEN
        RETURN apoc__compact_json(val);
    END IF;
    SELECT '{' || coalesce(
               string_agg(to_jsonb(g.kname)::text || ':' || apoc__compact_json(g.kval),
                          ',' ORDER BY (lower(g.kname) COLLATE "C")), '') || '}'
    INTO res
    FROM (
        SELECT (array_agg(e.k ORDER BY e.rn))[1] AS kname,
               (array_agg(e.v ORDER BY e.rn DESC))[1] AS kval
        FROM (SELECT je.key AS k, je.value AS v, row_number() OVER () AS rn
              FROM jsonb_each(val) je) e
        GROUP BY lower(e.k)
    ) g;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.convert.getJsonProperty(node, key, path = '', pathOptions = null):
-- parses the string property `key` as JSON; missing property -> null;
-- unparsable property raises (parity: APOC throws).  `path` uses SQL/JSON
-- jsonpath, which covers the common '$.a.b' JSONPath forms; pathOptions is
-- accepted for signature parity and ignored.
CREATE OR REPLACE FUNCTION apoc_convert_getjsonproperty(node jsonb, k text,
                                                        pth text DEFAULT '',
                                                        pathoptions jsonb DEFAULT NULL)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    prop text;
    parsed jsonb;
BEGIN
    prop := node ->> k;
    IF prop IS NULL THEN
        RETURN NULL;
    END IF;
    parsed := prop::jsonb;
    IF pth IS NOT NULL AND pth <> '' THEN
        RETURN jsonb_path_query_first(parsed, pth::jsonpath);
    END IF;
    RETURN parsed;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- apoc.convert.getJsonPropertyMap: like getJsonProperty but the result must
-- be a map (raises otherwise, like the Java ClassCastException).
CREATE OR REPLACE FUNCTION apoc_convert_getjsonpropertymap(node jsonb, k text,
                                                           pth text DEFAULT '',
                                                           pathoptions jsonb DEFAULT NULL)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res jsonb;
BEGIN
    res := apoc_convert_getjsonproperty(node, k, pth, pathoptions);
    IF res IS NULL THEN
        RETURN NULL;
    END IF;
    IF jsonb_typeof(res) <> 'object' THEN
        RAISE EXCEPTION 'apoc.convert.getJsonPropertyMap: value is not a map';
    END IF;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;
