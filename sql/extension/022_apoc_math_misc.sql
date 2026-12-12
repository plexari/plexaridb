-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Compatibility: apoc.math, apoc.number(.exact), apoc.bitwise,
-- apoc.json.path, apoc.data.url, apoc.label/node/rel/any, apoc.scoring,
-- apoc.version
-- ============================================================================
-- Semantics verified against Neo4j 5.15 + APOC 5.15 (see
-- test/differential/cases/apoc-misc.json). Notable APOC quirks reproduced:
--   * arabicToRoman uses APOC's extended symbol table (XM=990, XD=490),
--     truncates floats, and returns '' for values <= 0.
--   * romanToArabic is a greedy per-position tokenizer (two-char symbols
--     first); unknown characters contribute 0; null/'' return 0 (not null).
--   * exact.* mirror java.math.BigDecimal: add/sub keep max scale, mul adds
--     scales, div without precision keeps preferred scale
--     (scale(a)-scale(b)) and ERRORS on non-terminating expansions;
--     precision means SIGNIFICANT DIGITS (MathContext), not scale.
--   * bitwise.op works on 64-bit two's complement; '>>>' is the unsigned
--     shift; shift counts are masked with & 63 like a Java long shift.

-- ---------- internal helpers (BigDecimal-style rounding) ----------

-- Exact rounded division (a/b) at decimal scale s (s may be negative),
-- with a java.math.RoundingMode. All arithmetic is exact (integer div/mod),
-- so HALF_* tie detection is reliable.
CREATE OR REPLACE FUNCTION _apoc_round_div(a NUMERIC, b NUMERIC, s INTEGER, mode TEXT)
RETURNS NUMERIC
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n NUMERIC;          -- scaled dividend
    t NUMERIC;          -- truncated quotient (integer)
    r NUMERIC;          -- exact remainder
    sgn INTEGER;        -- sign of the quotient
    absr2 NUMERIC;
    absb NUMERIC;
    inc INTEGER;
BEGIN
    IF b = 0 THEN
        RAISE EXCEPTION 'Division by zero';
    END IF;
    n := a * power(10::numeric, s);
    t := div(n, b);
    r := n - t * b;
    sgn := CASE WHEN (n < 0) <> (b < 0) THEN -1 ELSE 1 END;
    absr2 := 2 * abs(r);
    absb := abs(b);
    inc := CASE upper(mode)
        WHEN 'DOWN'      THEN 0
        WHEN 'UP'        THEN CASE WHEN r <> 0 THEN 1 ELSE 0 END
        WHEN 'CEILING'   THEN CASE WHEN r <> 0 AND sgn > 0 THEN 1 ELSE 0 END
        WHEN 'FLOOR'     THEN CASE WHEN r <> 0 AND sgn < 0 THEN 1 ELSE 0 END
        WHEN 'HALF_UP'   THEN CASE WHEN absr2 >= absb THEN 1 ELSE 0 END
        WHEN 'HALF_DOWN' THEN CASE WHEN absr2 > absb THEN 1 ELSE 0 END
        WHEN 'HALF_EVEN' THEN CASE WHEN absr2 > absb THEN 1
                               WHEN absr2 = absb THEN
                                   CASE WHEN mod(t, 2) <> 0 THEN 1 ELSE 0 END
                               ELSE 0 END
        ELSE NULL
    END;
    IF inc IS NULL THEN
        IF upper(mode) = 'UNNECESSARY' THEN
            IF r <> 0 THEN
                RAISE EXCEPTION 'Rounding necessary';
            END IF;
            inc := 0;
        ELSE
            RAISE EXCEPTION 'Invalid rounding mode: %', mode;
        END IF;
    END IF;
    t := t + inc * sgn;
    IF s >= 0 THEN
        RETURN round(t / power(10::numeric, s), s);
    ELSE
        RETURN t * power(10::numeric, -s);  -- exact multiplication
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- Round x to `prec` SIGNIFICANT digits (java.math.MathContext semantics).
CREATE OR REPLACE FUNCTION _apoc_sig_round(x NUMERIC, prec INTEGER, mode TEXT)
RETURNS NUMERIC
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    s INTEGER;
BEGIN
    IF x = 0 OR prec <= 0 THEN
        RETURN x;
    END IF;
    s := prec - (floor(log(abs(x)))::integer + 1);
    RETURN _apoc_round_div(x, 1::numeric, s, mode);
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- ---------- apoc.math ----------

CREATE OR REPLACE FUNCTION apoc_math_cosh(val DOUBLE PRECISION)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT cosh(val); $$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_math_sinh(val DOUBLE PRECISION)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT sinh(val); $$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_math_tanh(val DOUBLE PRECISION)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT tanh(val); $$ LANGUAGE sql IMMUTABLE STRICT;

-- APOC yields null (Java Infinity does not survive the procedure surface)
-- for coth(0)/csch(0).
CREATE OR REPLACE FUNCTION apoc_math_coth(val DOUBLE PRECISION)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN val = 0 THEN NULL ELSE cosh(val) / sinh(val) END; $$
LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_math_csch(val DOUBLE PRECISION)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN val = 0 THEN NULL ELSE 1.0 / sinh(val) END; $$
LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_math_sech(val DOUBLE PRECISION)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT 1.0 / cosh(val); $$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_math_sigmoid(val DOUBLE PRECISION)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT 1.0 / (1.0 + exp(-val)); $$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_math_sigmoidprime(val DOUBLE PRECISION)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT (1.0 / (1.0 + exp(-val))) * (1.0 - 1.0 / (1.0 + exp(-val)));
$$ LANGUAGE sql IMMUTABLE STRICT;

-- Java numeric-type limits (Byte/Integer/Double).
CREATE OR REPLACE FUNCTION apoc_math_maxbyte()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT 127::bigint; $$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_math_minbyte()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT (-128)::bigint; $$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_math_maxint()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT 2147483647::bigint; $$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_math_minint()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT (-2147483648)::bigint; $$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_math_maxdouble()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT 1.7976931348623157e308::float8; $$ LANGUAGE sql IMMUTABLE;

-- Java Double.MIN_VALUE is the smallest positive denormal, not the most
-- negative double.
CREATE OR REPLACE FUNCTION apoc_math_mindouble()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT '5e-324'::float8; $$ LANGUAGE sql IMMUTABLE;

-- ---------- apoc.number (roman numerals) ----------

-- APOC's extended symbol table, including the non-standard XM=990 / XD=490
-- (so 1994 -> 'MXMIV', matching APOC exactly, not the classical MCMXCIV).
CREATE OR REPLACE FUNCTION apoc_number_arabictoroman(num NUMERIC)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    vals BIGINT[] := ARRAY[1000, 990, 900, 500, 490, 400, 100,
                           90, 50, 40, 10, 9, 5, 4, 1];
    syms TEXT[]   := ARRAY['M', 'XM', 'CM', 'D', 'XD', 'CD', 'C',
                           'XC', 'L', 'XL', 'X', 'IX', 'V', 'IV', 'I'];
    n BIGINT := trunc(num)::bigint;
    res TEXT := '';
    i INTEGER;
BEGIN
    IF n <= 0 THEN
        RETURN '';
    END IF;
    FOR i IN 1 .. array_length(vals, 1) LOOP
        WHILE n >= vals[i] LOOP
            res := res || syms[i];
            n := n - vals[i];
        END LOOP;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- Greedy per-position tokenizer (two-char symbols first). Unknown
-- characters contribute 0; null/'' return 0 (APOC behavior, hence not
-- STRICT). Note APOC parses 'IL' as I + L = 51, not 49.
CREATE OR REPLACE FUNCTION apoc_number_romantoarabic(roman TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    u TEXT;
    len INTEGER;
    i INTEGER := 1;
    total BIGINT := 0;
    pair TEXT;
    c TEXT;
BEGIN
    IF roman IS NULL OR roman = '' THEN
        RETURN 0;
    END IF;
    u := upper(roman);
    len := length(u);
    WHILE i <= len LOOP
        pair := substr(u, i, 2);
        CASE pair
            WHEN 'XM' THEN total := total + 990; i := i + 2; CONTINUE;
            WHEN 'CM' THEN total := total + 900; i := i + 2; CONTINUE;
            WHEN 'XD' THEN total := total + 490; i := i + 2; CONTINUE;
            WHEN 'CD' THEN total := total + 400; i := i + 2; CONTINUE;
            WHEN 'XC' THEN total := total + 90;  i := i + 2; CONTINUE;
            WHEN 'XL' THEN total := total + 40;  i := i + 2; CONTINUE;
            WHEN 'IX' THEN total := total + 9;   i := i + 2; CONTINUE;
            WHEN 'IV' THEN total := total + 4;   i := i + 2; CONTINUE;
            ELSE NULL;
        END CASE;
        c := substr(u, i, 1);
        total := total + CASE c
            WHEN 'M' THEN 1000
            WHEN 'D' THEN 500
            WHEN 'C' THEN 100
            WHEN 'L' THEN 50
            WHEN 'X' THEN 10
            WHEN 'V' THEN 5
            WHEN 'I' THEN 1
            ELSE 0
        END;
        i := i + 1;
    END LOOP;
    RETURN total;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ---------- apoc.number.exact (BigDecimal over PG NUMERIC) ----------

CREATE OR REPLACE FUNCTION apoc_number_exact_add(stringa TEXT, stringb TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- PG NUMERIC addition keeps max(scale(a), scale(b)), like BigDecimal.
    SELECT (stringa::numeric + stringb::numeric)::text;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_exact_sub(stringa TEXT, stringb TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT (stringa::numeric - stringb::numeric)::text;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_exact_mul(
    stringa TEXT, stringb TEXT,
    prec BIGINT DEFAULT 0, roundingmode TEXT DEFAULT 'HALF_UP')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    r NUMERIC := stringa::numeric * stringb::numeric;  -- scale = sa + sb
BEGIN
    IF prec > 0 THEN
        r := _apoc_sig_round(r, prec::integer, roundingmode);
    END IF;
    RETURN r::text;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_exact_div(
    stringa TEXT, stringb TEXT,
    prec BIGINT DEFAULT 0, roundingmode TEXT DEFAULT 'HALF_UP')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    a NUMERIC := stringa::numeric;
    b NUMERIC := stringb::numeric;
    approx NUMERIC;
    s INTEGER;
    qt NUMERIC;
    pref INTEGER;
BEGIN
    IF b = 0 THEN
        RAISE EXCEPTION 'Division by zero';
    END IF;
    IF prec > 0 THEN
        -- MathContext(prec, mode): round quotient to prec significant digits.
        approx := a / b;
        IF approx = 0 THEN
            RETURN '0';
        END IF;
        s := prec::integer - (floor(log(abs(approx)))::integer + 1);
        RETURN _apoc_round_div(a, b, s, roundingmode)::text;
    END IF;
    -- BigDecimal.divide() without MathContext: exact quotient required.
    -- Truncate at 40 fractional digits (exact), then verify by round-trip.
    qt := trim_scale(div(a * 1e40::numeric, b) * 1e-40::numeric);
    IF qt * b <> a THEN
        RAISE EXCEPTION 'Non-terminating decimal expansion; no exact representable decimal result.';
    END IF;
    -- Preferred scale is scale(a) - scale(b); pad with zeros if the exact
    -- quotient needs fewer digits (e.g. '10.00'/'2' -> '5.00').
    pref := greatest(scale(a) - scale(b), 0);
    RETURN round(qt, greatest(pref, scale(qt)))::text;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_exact_toexact(num BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT num; $$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_number_exact_tofloat(
    string TEXT, prec BIGINT DEFAULT 0, roundingmode TEXT DEFAULT 'HALF_UP')
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    x NUMERIC := string::numeric;
BEGIN
    IF prec > 0 THEN
        x := _apoc_sig_round(x, prec::integer, roundingmode);
    END IF;
    RETURN x::float8;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- Verified against APOC 5.15: unlike toFloat, toInteger IGNORES the
-- precision/roundingMode arguments and always behaves as
-- BigDecimal.longValue() — truncation toward zero.
CREATE OR REPLACE FUNCTION apoc_number_exact_tointeger(
    string TEXT, prec BIGINT DEFAULT 0, roundingmode TEXT DEFAULT 'HALF_UP')
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT trunc(string::numeric)::bigint;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ---------- apoc.bitwise ----------

-- 64-bit two's complement, Java long semantics: '>>' sign-extends,
-- '>>>' zero-fills, shift counts masked with & 63, '~' ignores b.
CREATE OR REPLACE FUNCTION apoc_bitwise_op(a BIGINT, operator TEXT, b BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF operator NOT IN ('&', '|', '^', '~', '<<', '>>', '>>>') THEN
        RAISE EXCEPTION 'Invalid bitwise operator: %', operator;
    END IF;
    RETURN CASE operator
        WHEN '&'   THEN a & b
        WHEN '|'   THEN a | b
        WHEN '^'   THEN a # b
        WHEN '~'   THEN ~a
        WHEN '<<'  THEN a << (b & 63)::integer
        WHEN '>>'  THEN a >> (b & 63)::integer
        WHEN '>>>' THEN ((a::bit(64)) >> (b & 63)::integer)::bigint
    END;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- ---------- apoc.json.path ----------

-- JSONPath over a JSON string via PG jsonpath. Like APOC/Jayway: a single
-- match returns the value itself, multiple matches return a list, no match
-- returns null. Dialect note: PG jsonpath has no Jayway '$..key' deep-scan
-- syntax (PG uses '$.**.key') — such paths error here.
CREATE OR REPLACE FUNCTION apoc_json_path(json_str TEXT, path TEXT DEFAULT '$')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    arr JSONB;
BEGIN
    arr := (SELECT jsonb_agg(v)
            FROM jsonb_path_query(json_str::jsonb, path::jsonpath) AS v);
    IF arr IS NULL THEN
        RETURN NULL;
    ELSIF jsonb_array_length(arr) = 1 THEN
        RETURN arr -> 0;
    END IF;
    RETURN arr;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- ---------- apoc.data.url ----------

-- Parse a URL into APOC's map shape: keys protocol/user/host/port/path/
-- file/query/anchor; absent components are null except path/file which are
-- ''. Unparseable strings return null (APOC catches URISyntaxException).
CREATE OR REPLACE FUNCTION apoc_data_url(url TEXT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    m TEXT[];
BEGIN
    m := regexp_match(url,
        '^([A-Za-z][A-Za-z0-9+.-]*)://(?:([^/?#@]*)@)?([^/?#:]*)(?::([0-9]+))?([^?#]*)(?:\?([^#]*))?(?:#(.*))?$');
    IF m IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object(
        'protocol', m[1],
        'user',     m[2],
        'host',     m[3],
        'port',     m[4]::integer,
        'path',     coalesce(m[5], ''),
        'file',     coalesce(m[5], '') ||
                    CASE WHEN m[6] IS NOT NULL THEN '?' || m[6] ELSE '' END,
        'query',    m[6],
        'anchor',   m[7]);
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- ---------- apoc.label / apoc.node / apoc.rel ----------

-- The Cypher bridge passes node/relationship arguments as their _id BIGINT.
-- APOC returns false (not null) for a null node, hence not STRICT.
CREATE OR REPLACE FUNCTION apoc_label_exists(nid BIGINT, label TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT EXISTS (
        SELECT 1 FROM apoc__graph_nodes
        WHERE node_id = nid
          AND (node_type = label OR label = ANY(node_labels)));
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_node_id(nid BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT nid; $$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_rel_id(eid BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT eid; $$ LANGUAGE sql IMMUTABLE STRICT;

-- Neo4j returns the NODE; PlexariDB returns its id.  A comparison by
-- identity agrees with Neo4j; a comparison of the raw value does not.
CREATE OR REPLACE FUNCTION apoc_rel_startnode(eid BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT from_node FROM apoc__graph_edges WHERE edge_id = eid; $$
LANGUAGE sql STABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_rel_endnode(eid BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT to_node FROM apoc__graph_edges WHERE edge_id = eid; $$
LANGUAGE sql STABLE STRICT;

-- ---------- apoc.any ----------

CREATE OR REPLACE FUNCTION apoc_any_property(obj JSONB, key TEXT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT obj -> key; $$ LANGUAGE sql IMMUTABLE STRICT;

-- keys = null means "all properties" (APOC default), so not STRICT.
-- Requested keys absent from the map are omitted, matching APOC.  A node
-- or relationship gives its user properties only (pdb_entity_user_props).
CREATE OR REPLACE FUNCTION apoc_any_properties(obj JSONB, keys JSONB DEFAULT NULL)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN obj IS NULL THEN NULL
        WHEN keys IS NULL OR keys = 'null'::jsonb THEN pdb_entity_user_props(obj)
        ELSE (SELECT coalesce(jsonb_object_agg(k, p -> k), '{}'::jsonb)
              FROM pdb_entity_user_props(obj) AS p,
                   jsonb_array_elements_text(keys) AS k
              WHERE p ? k)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- ---------- apoc.scoring ----------

CREATE OR REPLACE FUNCTION apoc_scoring_existence(score BIGINT, exists_flag BOOLEAN)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN exists_flag THEN score::float8 ELSE 0.0::float8 END;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- Pareto (80/20) scoring: 0 below the threshold, otherwise
-- max * (1 - e^(-score * ln(5) / eightyPercentValue)) so that
-- score == eightyPercentValue yields 80% of maximumValue.
CREATE OR REPLACE FUNCTION apoc_scoring_pareto(
    minimumthreshold BIGINT, eightypercentvalue BIGINT,
    maximumvalue BIGINT, score BIGINT)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN score < minimumthreshold THEN 0.0::float8
        ELSE maximumvalue::float8 *
             (1.0 - exp(-score::float8 * ln(5.0::float8)
                        / eightypercentvalue::float8))
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ---------- apoc.version ----------

-- The version of PlexariDB's APOC-compatible surface.  A test against Neo4j
-- should check that it exists (IS NOT NULL), not that it equals Neo4j's
-- '5.15.0'.
CREATE OR REPLACE FUNCTION apoc_version()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT '5.15.0-plexaridb'::text; $$ LANGUAGE sql IMMUTABLE;
