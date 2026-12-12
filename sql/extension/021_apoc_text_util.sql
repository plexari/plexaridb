-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Compatibility: apoc.text.* / apoc.util.* / apoc.hashing.fingerprint
-- ============================================================================
-- Behaviors mirror real APOC 5.15 exactly (probed against Neo4j 5.15 + APOC):
--   * base64Url variants keep '=' padding and use the '-_' alphabet
--   * hexValue uses Java width rules (%04X / %08X / %016X, int truncation
--     for values <= 0xFFFF, so -1 -> 'FFFFFFFF')
--   * jaroWinklerDistance is a DISTANCE (1 - similarity, no boost threshold)
--   * apoc.util.sha*(list) hashes the concatenation of Java
--     String.valueOf() of each element (null -> '', list -> '[a, b]',
--     map -> '{k=v}')
--   * apoc.hashing.fingerprint feeds scalars raw, recurses into lists raw,
--     and for maps feeds key || uppercase-hex(md5(feed(value))) over
--     lexicographically sorted keys
--
-- External helpers: sha1 needs pgcrypto's digest(); doubleMetaphone needs
-- fuzzystrmatch's dmetaphone(). Both are looked up dynamically (plexaridb or
-- public schema) and raise a clear error when the extension is absent, so
-- this file loads cleanly without them.

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------

-- Java String.valueOf() rendering for values nested inside containers
-- (null prints as 'null', lists as '[a, b]', maps as '{k=v}').
CREATE OR REPLACE FUNCTION pdb_apoc_java_string(v JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE jsonb_typeof(v)
        WHEN 'null' THEN 'null'
        WHEN 'string' THEN v #>> '{}'
        WHEN 'number' THEN v::text
        WHEN 'boolean' THEN v::text
        WHEN 'array' THEN '[' || coalesce(
            (SELECT string_agg(pdb_apoc_java_string(e.val), ', ' ORDER BY e.ord)
             FROM jsonb_array_elements(v) WITH ORDINALITY AS e(val, ord)), '') || ']'
        WHEN 'object' THEN '{' || coalesce(
            (SELECT string_agg(e.key || '=' || pdb_apoc_java_string(e.value),
                               ', ' ORDER BY e.key COLLATE "C")
             FROM jsonb_each(v) AS e(key, value)), '') || '}'
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- APOC hexHash() input: concatenation of per-element strings where a
-- top-level NULL element contributes the empty string.
CREATE OR REPLACE FUNCTION pdb_apoc_hash_input(vals JSONB)
RETURNS BYTEA
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT convert_to(coalesce(
        (SELECT string_agg(
                    CASE WHEN jsonb_typeof(e.val) = 'null' THEN ''
                         ELSE pdb_apoc_java_string(e.val) END, '' ORDER BY e.ord)
         FROM jsonb_array_elements(vals) WITH ORDINALITY AS e(val, ord)), ''),
        'UTF8');
$$ LANGUAGE sql IMMUTABLE STRICT;

-- Codepoint-based Levenshtein distance (no fuzzystrmatch dependency).
CREATE OR REPLACE FUNCTION pdb_apoc_levenshtein(a TEXT, b TEXT)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    s TEXT[] := string_to_array(a, NULL);
    t TEXT[] := string_to_array(b, NULL);
    la INT := coalesce(cardinality(s), 0);
    lb INT := coalesce(cardinality(t), 0);
    prev INT[];
    cur INT[];
    i INT; j INT;
BEGIN
    IF la = 0 THEN RETURN lb; END IF;
    IF lb = 0 THEN RETURN la; END IF;
    prev := ARRAY(SELECT generate_series(0, lb));
    FOR i IN 1..la LOOP
        cur := ARRAY[i];
        FOR j IN 1..lb LOOP
            cur := cur || least(prev[j + 1] + 1,
                                cur[j] + 1,
                                prev[j] + CASE WHEN s[i] = t[j] THEN 0 ELSE 1 END);
        END LOOP;
        prev := cur;
    END LOOP;
    RETURN prev[lb + 1];
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- commons-codec US-English Soundex including the H/W bridging rule
-- (PG fuzzystrmatch's soundex lacks it: Ashcraft -> A226, APOC gives A261).
CREATE OR REPLACE FUNCTION pdb_apoc_soundex(word TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    m CONSTANT TEXT := '01230120022455012623010202';
    s TEXT := upper(regexp_replace(word, '[^A-Za-z]', '', 'g'));
    out TEXT;
    last_code TEXT;
    mapped TEXT;
    ch TEXT; hw TEXT; pre TEXT;
    i INT;
    cnt INT := 1;
BEGIN
    IF s = '' THEN RETURN ''; END IF;
    out := substr(s, 1, 1);
    last_code := substr(m, ascii(out) - 64, 1);
    i := 2;
    WHILE i <= length(s) AND cnt < 4 LOOP
        ch := substr(s, i, 1);
        mapped := substr(m, ascii(ch) - 64, 1);
        -- H/W rule: a consonant separated from an identical-code consonant
        -- by H or W is dropped entirely (lastCode untouched).
        IF i >= 3 AND mapped <> '0' THEN
            hw := substr(s, i - 1, 1);
            IF hw IN ('H', 'W') THEN
                pre := substr(s, i - 2, 1);
                IF substr(m, ascii(pre) - 64, 1) = mapped OR pre IN ('H', 'W') THEN
                    mapped := NULL;
                END IF;
            END IF;
        END IF;
        IF mapped IS NOT NULL THEN
            IF mapped <> '0' AND mapped <> last_code THEN
                out := out || mapped;
                cnt := cnt + 1;
            END IF;
            last_code := mapped;
        END IF;
        i := i + 1;
    END LOOP;
    RETURN rpad(out, 4, '0');
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- Jaro-Winkler similarity (commons-text semantics: boost applied
-- unconditionally, prefix capped at 4), codepoint-based.
CREATE OR REPLACE FUNCTION pdb_apoc_jaro_winkler_sim(a TEXT, b TEXT)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    s TEXT[] := string_to_array(a, NULL);
    t TEXT[] := string_to_array(b, NULL);
    la INT := coalesce(cardinality(s), 0);
    lb INT := coalesce(cardinality(t), 0);
    win INT;
    sfl BOOL[]; tfl BOOL[];
    m INT := 0;
    trans INT := 0;
    i INT; j INT; k INT;
    jaro DOUBLE PRECISION;
    prefix INT := 0;
BEGIN
    IF la = 0 AND lb = 0 THEN RETURN 1.0; END IF;
    IF la = 0 OR lb = 0 THEN RETURN 0.0; END IF;
    win := greatest(la, lb) / 2 - 1;
    IF win < 0 THEN win := 0; END IF;
    sfl := array_fill(false, ARRAY[la]);
    tfl := array_fill(false, ARRAY[lb]);
    FOR i IN 1..la LOOP
        FOR j IN greatest(1, i - win)..least(lb, i + win) LOOP
            IF NOT tfl[j] AND s[i] = t[j] THEN
                sfl[i] := true;
                tfl[j] := true;
                m := m + 1;
                EXIT;
            END IF;
        END LOOP;
    END LOOP;
    IF m = 0 THEN RETURN 0.0; END IF;
    k := 1;
    FOR i IN 1..la LOOP
        IF sfl[i] THEN
            WHILE NOT tfl[k] LOOP k := k + 1; END LOOP;
            IF s[i] <> t[k] THEN trans := trans + 1; END IF;
            k := k + 1;
        END IF;
    END LOOP;
    jaro := (m::float8 / la + m::float8 / lb +
             (m - trans / 2)::float8 / m) / 3.0;
    WHILE prefix < least(4, la, lb) AND s[prefix + 1] = t[prefix + 1] LOOP
        prefix := prefix + 1;
    END LOOP;
    RETURN jaro + prefix * 0.1 * (1.0 - jaro);
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- Per-word character bigrams of lowercased text (APOC SorensenDice helper).
CREATE OR REPLACE FUNCTION pdb_apoc_bigrams(t TEXT)
RETURNS TEXT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(array_agg(substr(w.word, g.i, 2)), '{}'::text[])
    FROM regexp_split_to_table(t, '\s+') AS w(word)
    CROSS JOIN LATERAL generate_series(1, length(w.word) - 1) AS g(i)
    WHERE w.word <> '';
$$ LANGUAGE sql IMMUTABLE STRICT;

-- apoc.hashing.fingerprint feed: scalar -> raw string, list -> concatenated
-- feeds, map -> key || MD5HEX(feed(value)) over sorted, non-excluded keys.
CREATE OR REPLACE FUNCTION pdb_apoc_fingerprint_feed(v JSONB, excl JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN v IS NULL THEN ''
        ELSE CASE jsonb_typeof(v)
            WHEN 'null' THEN ''
            WHEN 'string' THEN v #>> '{}'
            WHEN 'number' THEN v::text
            WHEN 'boolean' THEN v::text
            WHEN 'array' THEN coalesce(
                (SELECT string_agg(pdb_apoc_fingerprint_feed(e.val, excl),
                                   '' ORDER BY e.ord)
                 FROM jsonb_array_elements(v) WITH ORDINALITY AS e(val, ord)), '')
            WHEN 'object' THEN coalesce(
                (SELECT string_agg(
                            e.key || upper(md5(pdb_apoc_fingerprint_feed(e.value, excl))),
                            '' ORDER BY e.key COLLATE "C")
                 FROM jsonb_each(v) AS e(key, value)
                 WHERE NOT coalesce(excl, '[]'::jsonb) @> to_jsonb(e.key)), '')
        END
    END;
$$ LANGUAGE sql IMMUTABLE;

-- Cypher-literal rendering for apoc.text.toCypher (no string escaping,
-- map keys sorted, backticks for non-identifier keys — probed semantics).
CREATE OR REPLACE FUNCTION pdb_apoc_tocypher(v JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN v IS NULL THEN 'null'
        ELSE CASE jsonb_typeof(v)
            WHEN 'null' THEN 'null'
            WHEN 'string' THEN '''' || (v #>> '{}') || ''''
            WHEN 'number' THEN v::text
            WHEN 'boolean' THEN v::text
            WHEN 'array' THEN '[' || coalesce(
                (SELECT string_agg(pdb_apoc_tocypher(e.val), ',' ORDER BY e.ord)
                 FROM jsonb_array_elements(v) WITH ORDINALITY AS e(val, ord)), '') || ']'
            WHEN 'object' THEN '{' || coalesce(
                (SELECT string_agg(
                            CASE WHEN e.key ~ '^[A-Za-z_][A-Za-z0-9_]*$'
                                 THEN e.key ELSE '`' || e.key || '`' END
                            || ':' || pdb_apoc_tocypher(e.value),
                            ',' ORDER BY e.key COLLATE "C")
                 FROM jsonb_each(v) AS e(key, value)), '') || '}'
        END
    END;
$$ LANGUAGE sql IMMUTABLE;

-- ---------------------------------------------------------------------------
-- apoc.text.* — base64 / URL codecs
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION apoc_text_base64encode(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT replace(encode(convert_to(t, 'UTF8'), 'base64'), E'\n', '');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_base64decode(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Java's decoder accepts unpadded input; PG's does not, so re-pad.
    SELECT convert_from(decode(
        t || repeat('=', (4 - length(t) % 4) % 4), 'base64'), 'UTF8');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_base64urlencode(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC keeps '=' padding and swaps to the URL-safe '-_' alphabet.
    SELECT translate(
        replace(encode(convert_to(t, 'UTF8'), 'base64'), E'\n', ''),
        '+/', '-_');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_base64urldecode(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT convert_from(decode(
        translate(t, '-_', '+/')
        || repeat('=', (4 - length(t) % 4) % 4), 'base64'), 'UTF8');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_urlencode(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    out TEXT := '';
    c TEXT;
    b BYTEA;
    i INT;
BEGIN
    -- Java URLEncoder: [A-Za-z0-9.*_-] kept, space -> '+', rest -> %XX
    -- per UTF-8 byte ('~' IS percent-encoded, unlike RFC 3986 encoders).
    FOREACH c IN ARRAY coalesce(string_to_array(t, NULL), '{}'::text[]) LOOP
        IF c = ' ' THEN
            out := out || '+';
        ELSIF c ~ '^[A-Za-z0-9.*_-]$' THEN
            out := out || c;
        ELSE
            b := convert_to(c, 'UTF8');
            FOR i IN 0..length(b) - 1 LOOP
                out := out || '%' || lpad(upper(to_hex(get_byte(b, i))), 2, '0');
            END LOOP;
        END IF;
    END LOOP;
    RETURN out;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_urldecode(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    buf BYTEA := ''::bytea;
    n INT := char_length(t);
    i INT := 1;
    c TEXT;
    hex TEXT;
BEGIN
    WHILE i <= n LOOP
        c := substr(t, i, 1);
        IF c = '+' THEN
            buf := buf || convert_to(' ', 'UTF8');
            i := i + 1;
        ELSIF c = '%' THEN
            hex := substr(t, i + 1, 2);
            IF hex !~ '^[0-9A-Fa-f]{2}$' THEN
                RAISE EXCEPTION 'URLDecoder: Illegal hex characters in escape (%%) pattern';
            END IF;
            buf := buf || decode(hex, 'hex');
            i := i + 3;
        ELSE
            buf := buf || convert_to(c, 'UTF8');
            i := i + 1;
        END IF;
    END LOOP;
    RETURN convert_from(buf, 'UTF8');
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- ---------------------------------------------------------------------------
-- apoc.text.* — character / formatting helpers
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION apoc_text_bytecount(t TEXT, charset TEXT DEFAULT 'UTF-8')
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    cs TEXT := upper(charset);
    units BIGINT;
BEGIN
    -- UTF-16 code units: one per BMP codepoint, two per astral codepoint.
    units := char_length(t) + (SELECT count(*)
                               FROM unnest(string_to_array(t, NULL)) AS c
                               WHERE ascii(c) > 65535);
    RETURN CASE cs
        WHEN 'UTF-8' THEN octet_length(convert_to(t, 'UTF8'))
        WHEN 'UTF8' THEN octet_length(convert_to(t, 'UTF8'))
        WHEN 'UTF-16' THEN 2 * units + 2  -- Java's UTF-16 encoder emits a BOM
        WHEN 'UTF-16BE' THEN 2 * units
        WHEN 'UTF-16LE' THEN 2 * units
        WHEN 'ISO-8859-1' THEN char_length(t)
        WHEN 'US-ASCII' THEN char_length(t)
        ELSE NULL
    END;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_capitalizeall(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC: split(" "), capitalize each part, join " ", trim — interior
    -- runs of spaces survive (empty parts), leading/trailing whitespace dies.
    SELECT btrim(coalesce(
        (SELECT string_agg(
                    CASE WHEN u.part = '' THEN ''
                         ELSE upper(substr(u.part, 1, 1)) || substr(u.part, 2) END,
                    ' ' ORDER BY u.ord)
         FROM unnest(string_to_array(t, ' ')) WITH ORDINALITY AS u(part, ord)),
        ''), E' \t\n\r');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_decapitalize(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT lower(substr(t, 1, 1)) || substr(t, 2);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_decapitalizeall(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT btrim(coalesce(
        (SELECT string_agg(
                    CASE WHEN u.part = '' THEN ''
                         ELSE lower(substr(u.part, 1, 1)) || substr(u.part, 2) END,
                    ' ' ORDER BY u.ord)
         FROM unnest(string_to_array(t, ' ')) WITH ORDINALITY AS u(part, ord)),
        ''), E' \t\n\r');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_code(codepoint BIGINT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC casts to a Java char: null outside the BMP. PostgreSQL cannot
    -- represent NUL or lone surrogates in text, so those also yield null.
    SELECT CASE
        WHEN codepoint < 1 OR codepoint > 65535 THEN NULL
        WHEN codepoint BETWEEN 55296 AND 57343 THEN NULL
        ELSE chr(codepoint::int)
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_hexcharat(t TEXT, idx BIGINT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    units INT[] := '{}';
    c TEXT;
    cp INT;
BEGIN
    -- Index is in UTF-16 code units; astral codepoints become a
    -- surrogate pair ('a😀' at 1 -> 'D83D', at 2 -> 'DE00').
    IF idx < 0 THEN RETURN NULL; END IF;
    FOREACH c IN ARRAY coalesce(string_to_array(t, NULL), '{}'::text[]) LOOP
        cp := ascii(c);
        IF cp > 65535 THEN
            units := units || (55296 + ((cp - 65536) / 1024))
                           || (56320 + ((cp - 65536) % 1024));
        ELSE
            units := units || cp;
        END IF;
        EXIT WHEN cardinality(units) > idx;
    END LOOP;
    IF idx >= cardinality(units) THEN RETURN NULL; END IF;
    RETURN lpad(upper(to_hex(units[idx + 1])), 4, '0');
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_hexvalue(value BIGINT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Java width rules: %016X above 2^32-1, %08X above 2^16-1, otherwise
    -- %04X of the value truncated to int (so -1 -> 'FFFFFFFF').
    SELECT CASE
        WHEN value > 4294967295 THEN lpad(upper(to_hex(value)), 16, '0')
        WHEN value > 65535 THEN lpad(upper(to_hex(value)), 8, '0')
        ELSE (SELECT lpad(s.h, greatest(4, length(s.h)), '0')  -- lpad truncates: -1 -> 'FFFFFFFF' must survive
              FROM (SELECT upper(to_hex(((value % 4294967296) + 4294967296) % 4294967296))) AS s(h))
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_indexesof(t TEXT, lookup TEXT,
                                               from_idx BIGINT DEFAULT 0,
                                               to_idx BIGINT DEFAULT -1)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    len INT := char_length(t);
    f INT := greatest(from_idx, 0)::int;
    upto INT;
    res BIGINT[] := '{}';
    pos INT;
    rel INT;
    idx INT;
    p INT;
BEGIN
    upto := CASE WHEN to_idx < 0 OR to_idx > len THEN len ELSE to_idx::int END;
    IF lookup = '' THEN
        FOR p IN f..upto - 1 LOOP
            res := res || p::bigint;
        END LOOP;
        RETURN to_jsonb(res);
    END IF;
    pos := f;
    LOOP
        rel := position(lookup IN substr(t, pos + 1));
        EXIT WHEN rel = 0;
        idx := pos + rel - 1;
        EXIT WHEN idx >= upto;
        res := res || idx::bigint;
        pos := idx + 1;
    END LOOP;
    RETURN to_jsonb(res);
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_regreplace(t TEXT, regex TEXT, replacement TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Java replacement syntax: '$1' group references -> PG '\1'.
    SELECT regexp_replace(t, regex,
        regexp_replace(replace(replacement, '\', '\\'), '\$([0-9])', '\\\1', 'g'),
        'g');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_swapcase(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Per-character swap (Java Character semantics): characters whose
    -- counterpart is not a single character (e.g. 'ß') stay unchanged.
    SELECT coalesce(
        (SELECT string_agg(
                    CASE
                        WHEN u.c <> lower(u.c) AND u.c = upper(u.c)
                             AND char_length(lower(u.c)) = 1 THEN lower(u.c)
                        WHEN u.c <> upper(u.c) AND u.c = lower(u.c)
                             AND char_length(upper(u.c)) = 1 THEN upper(u.c)
                        ELSE u.c
                    END, '' ORDER BY u.ord)
         FROM unnest(string_to_array(t, NULL)) WITH ORDINALITY AS u(c, ord)), '');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_touppercase(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- UPPER_SNAKE conversion: '_' before each ASCII capital, every
    -- non-ASCII-alphanumeric run becomes a single '_', trim, uppercase
    -- ('wOrld-foo' -> 'W_ORLD_FOO', 'héllo' -> 'H_LLO').
    SELECT upper(btrim(
        regexp_replace(
            regexp_replace(t, '([A-Z])', '_\1', 'g'),
            '[^A-Za-z0-9]+', '_', 'g'),
        '_'));
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_tocypher(value JSONB, config JSONB DEFAULT '{}')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT pdb_apoc_tocypher(value);
$$ LANGUAGE sql IMMUTABLE;

-- ---------------------------------------------------------------------------
-- apoc.text.* — similarity metrics
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION apoc_text_levenshteindistance(a TEXT, b TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT pdb_apoc_levenshtein(a, b)::bigint;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_levenshteinsimilarity(a TEXT, b TEXT)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN char_length(a) = 0 AND char_length(b) = 0 THEN 1.0::float8
        ELSE 1.0 - pdb_apoc_levenshtein(a, b)::float8
                   / greatest(char_length(a), char_length(b))
    END;
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_hammingdistance(a TEXT, b TEXT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    la INT := char_length(a);
    d BIGINT := 0;
    i INT;
BEGIN
    IF la <> char_length(b) THEN
        RAISE EXCEPTION 'apoc.text.hammingDistance: strings must have the same length';
    END IF;
    FOR i IN 1..la LOOP
        IF substr(a, i, 1) <> substr(b, i, 1) THEN
            d := d + 1;
        END IF;
    END LOOP;
    RETURN d;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_jarowinklerdistance(a TEXT, b TEXT)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- APOC returns a DISTANCE: 1 - Jaro-Winkler similarity.
    SELECT 1.0 - pdb_apoc_jaro_winkler_sim(a, b);
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_sorensendicesimilarity(a TEXT, b TEXT,
                                                            language_tag TEXT DEFAULT 'en')
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    la TEXT := lower(a);
    lb TEXT := lower(b);
    b1 TEXT[];
    b2 TEXT[];
    total INT;
    inter BIGINT;
BEGIN
    IF la = lb THEN RETURN 1.0; END IF;
    b1 := pdb_apoc_bigrams(la);
    b2 := pdb_apoc_bigrams(lb);
    total := cardinality(b1) + cardinality(b2);
    IF total = 0 THEN RETURN 'NaN'::float8; END IF;
    SELECT coalesce(sum(least(x.c1, y.c2)), 0) INTO inter
    FROM (SELECT g, count(*) AS c1 FROM unnest(b1) g GROUP BY g) x
    JOIN (SELECT g, count(*) AS c2 FROM unnest(b2) g GROUP BY g) y USING (g);
    RETURN 2.0 * inter / total;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_fuzzymatch(a TEXT, b TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Edits allowed scale with the FIRST string's length: <3 -> 0,
    -- <5 -> 1, otherwise 2 (case-sensitive Levenshtein).
    SELECT pdb_apoc_levenshtein(a, b) <=
           CASE WHEN char_length(a) < 3 THEN 0
                WHEN char_length(a) < 5 THEN 1
                ELSE 2 END;
$$ LANGUAGE sql IMMUTABLE STRICT;

-- ---------------------------------------------------------------------------
-- apoc.text.* — phonetic
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION apoc_text_phonetic(t TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    -- Soundex per \W+-separated token, concatenated
    -- ('Hello World' -> 'H400W643').
    SELECT coalesce(
        (SELECT string_agg(pdb_apoc_soundex(w.tok), '' ORDER BY w.ord)
         FROM regexp_split_to_table(t, '[^A-Za-z0-9_]+')
              WITH ORDINALITY AS w(tok, ord)), '');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_text_doublemetaphone(value TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res TEXT;
BEGIN
    -- Double Metaphone per \W+-separated token, concatenated. Delegates to
    -- fuzzystrmatch's dmetaphone (verified identical to commons-codec on
    -- APOC probes); looked up dynamically so this file loads without it.
    IF to_regprocedure('plexaridb.dmetaphone(text)') IS NOT NULL THEN
        SELECT coalesce(string_agg(plexaridb.dmetaphone(w.tok), '' ORDER BY w.ord), '')
        INTO res
        FROM regexp_split_to_table(value, '[^A-Za-z0-9_]+')
             WITH ORDINALITY AS w(tok, ord);
    ELSIF to_regprocedure('public.dmetaphone(text)') IS NOT NULL THEN
        SELECT coalesce(string_agg(public.dmetaphone(w.tok), '' ORDER BY w.ord), '')
        INTO res
        FROM regexp_split_to_table(value, '[^A-Za-z0-9_]+')
             WITH ORDINALITY AS w(tok, ord);
    ELSE
        RAISE EXCEPTION 'apoc.text.doubleMetaphone requires the fuzzystrmatch extension'
            USING HINT = 'Run: CREATE EXTENSION IF NOT EXISTS fuzzystrmatch';
    END IF;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

-- ---------------------------------------------------------------------------
-- apoc.util.* — hashes and predicates
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION apoc_util_sha1(vals JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    data BYTEA := pdb_apoc_hash_input(vals);
BEGIN
    -- SHA-1 has no PostgreSQL built-in; use pgcrypto's digest() wherever
    -- it is installed, with a clear error when it is not.
    IF to_regprocedure('plexaridb.digest(bytea,text)') IS NOT NULL THEN
        RETURN encode(plexaridb.digest(data, 'sha1'), 'hex');
    ELSIF to_regprocedure('public.digest(bytea,text)') IS NOT NULL THEN
        RETURN encode(public.digest(data, 'sha1'), 'hex');
    ELSE
        RAISE EXCEPTION 'apoc.util.sha1 requires the pgcrypto extension'
            USING HINT = 'Run: CREATE EXTENSION IF NOT EXISTS pgcrypto';
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_util_sha256(vals JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT encode(sha256(pdb_apoc_hash_input(vals)), 'hex');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_util_sha384(vals JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT encode(sha384(pdb_apoc_hash_input(vals)), 'hex');
$$ LANGUAGE sql IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION apoc_util_sha512(vals JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT encode(sha512(pdb_apoc_hash_input(vals)), 'hex');
$$ LANGUAGE sql IMMUTABLE STRICT;

-- apoc.util.validatePredicate: as APOC, it formats the message with the
-- params (String.format) and rejects a null predicate.
CREATE OR REPLACE FUNCTION apoc_util_validatepredicate(predicate BOOLEAN,
                                                       message TEXT,
                                                       params JSONB DEFAULT '[]')
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    msg TEXT := coalesce(message, '');
    el JSONB;
    rep TEXT;
    p INT;
BEGIN
    IF predicate IS NULL THEN
        RAISE EXCEPTION 'apoc.util.validatePredicate: predicate must not be null';
    END IF;
    IF predicate THEN
        IF params IS NOT NULL AND jsonb_typeof(params) = 'array' THEN
            FOR el IN SELECT e FROM jsonb_array_elements(params) AS e LOOP
                rep := CASE WHEN jsonb_typeof(el) = 'string'
                            THEN el #>> '{}' ELSE el::text END;
                p := strpos(msg, '%s');
                IF p = 0 OR (strpos(msg, '%d') > 0 AND strpos(msg, '%d') < p) THEN
                    p := strpos(msg, '%d');
                END IF;
                IF p > 0 THEN
                    msg := overlay(msg PLACING rep FROM p FOR 2);
                END IF;
            END LOOP;
        END IF;
        RAISE EXCEPTION '%', msg;
    END IF;
    RETURN true;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ---------------------------------------------------------------------------
-- apoc.hashing.fingerprint
-- ---------------------------------------------------------------------------
-- fingerprintGraph / fingerprinting are intentionally omitted: they require
-- whole-graph access / config-driven node digests, out of scope here.

CREATE OR REPLACE FUNCTION apoc_hashing_fingerprint(value JSONB,
                                                    excluded_property_keys JSONB DEFAULT '[]')
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT upper(md5(pdb_apoc_fingerprint_feed(value, excluded_property_keys)));
$$ LANGUAGE sql IMMUTABLE;
