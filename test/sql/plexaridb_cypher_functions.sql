-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher Built-in Function Tests
-- Tests string, math, collection, and conversion functions
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ==============================================================================
-- Setup: Create test data
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Create test nodes using Cypher CREATE
SELECT * FROM pdb_cypher('CREATE (n:TestFunc {name: ''Alice'', age: 30})');
SELECT * FROM pdb_cypher('CREATE (n:TestFunc {name: ''Bob'', age: 25})');
SELECT * FROM pdb_cypher('CREATE (n:TestFunc {name: ''Charlie'', age: 35})');
-- One Sentinel node: a scalar test matches it to run once.
SELECT pdb_create_node(9999, 'Sentinel', '{"val": 1}'::jsonb);

-- ==============================================================================
-- String Functions: split
-- ==============================================================================
SELECT 'Test: split' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN split(''hello-world-test'', ''-'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN split(''a,b,c'', '','') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN split(''no_delim'', '','') AS result'
);

-- ==============================================================================
-- String Functions: substring
-- ==============================================================================
SELECT 'Test: substring' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN substring(''hello world'', 0, 5) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN substring(''hello world'', 6) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN substring(''hello'', 0, 100) AS result'
);

-- ==============================================================================
-- String Functions: replace
-- ==============================================================================
SELECT 'Test: replace' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN replace(''hello world'', ''world'', ''cypher'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN replace(''aaa'', ''a'', ''bb'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN replace(''hello'', ''xyz'', ''abc'') AS result'
);

-- ==============================================================================
-- String Functions: left and right
-- ==============================================================================
SELECT 'Test: left and right' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN left(''hello world'', 5) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN right(''hello world'', 5) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN left(''hi'', 10) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN right(''hi'', 10) AS result'
);

-- ==============================================================================
-- String Functions: ltrim, rtrim
-- ==============================================================================
SELECT 'Test: ltrim and rtrim' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN ltrim(''  hello  '') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN rtrim(''  hello  '') AS result'
);

-- ==============================================================================
-- String Functions: reverse (string)
-- ==============================================================================
SELECT 'Test: reverse string' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reverse(''hello'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reverse(''abcde'') AS result'
);

-- ==============================================================================
-- Collection Functions: reverse (list)
-- ==============================================================================
SELECT 'Test: reverse list' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reverse([1, 2, 3]) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reverse([''a'', ''b'', ''c'']) AS result'
);
-- reverse() over maps keeps each map whole; it reverses the list, not
-- the maps' contents.
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reverse([{a:1}, {a:2}, {a:3}]) AS result'
);
-- Reverse over nested arrays
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reverse([[1,2], [3,4], [5,6]]) AS result'
);

-- ==============================================================================
-- Collection Functions: tail
-- ==============================================================================
SELECT 'Test: tail' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN tail([1, 2, 3, 4]) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN tail([''only'']) AS result'
);

-- ==============================================================================
-- Conversion Functions: toBoolean
-- ==============================================================================
SELECT 'Test: toBoolean' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN toBoolean(''true'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN toBoolean(''false'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN toBoolean(''TRUE'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN toBoolean(true) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN toBoolean(false) AS result'
);

-- ==============================================================================
-- Math Functions: log, log10, exp
-- ==============================================================================
SELECT 'Test: log, log10, exp' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN log(2.718281828) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN log10(100) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN exp(1) AS result'
);

-- ==============================================================================
-- Math Functions: trigonometric
-- ==============================================================================
SELECT 'Test: trig functions' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN sin(0) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN cos(0) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN tan(0) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN asin(1) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN acos(1) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN atan(1) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN atan2(1, 1) AS result'
);

-- ==============================================================================
-- Math Functions: constants
-- ==============================================================================
SELECT 'Test: pi and e' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN pi() AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN e() AS result'
);

-- ==============================================================================
-- Math Functions: sign
-- ==============================================================================
SELECT 'Test: sign' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN sign(42) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN sign(-5) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN sign(0) AS result'
);

-- ==============================================================================
-- Math Functions: rand (verify it runs without error)
-- ==============================================================================
SELECT 'Test: rand returns value' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) WITH rand() AS r RETURN r < 1.0 AND NOT r < 0.0 AS result'
);

-- ==============================================================================
-- Functions with node data
-- ==============================================================================
SELECT 'Test: functions with MATCH' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:TestFunc) RETURN left(n.name, 3) AS short_name ORDER BY short_name'
);
SELECT * FROM pdb_cypher(
    'MATCH (n:TestFunc) RETURN replace(n.name, ''li'', ''LI'') AS modified ORDER BY modified'
);
SELECT * FROM pdb_cypher(
    'MATCH (n:TestFunc) RETURN sign(n.age - 30) AS age_sign, n.name AS name ORDER BY name'
);

-- ==============================================================================
-- Null handling
-- ==============================================================================
SELECT 'Test: null handling' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN split(null, '','') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN substring(null, 0, 5) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reverse(null) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN tail(null) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN log(null) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN sign(null) AS result'
);

-- ==============================================================================
-- floor, round, sqrt, power and other basic functions
-- ==============================================================================
SELECT 'Test: existing functions still work' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN toLower(''HELLO'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN toUpper(''hello'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN trim(''  hi  '') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN size([1,2,3]) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN head([1,2,3]) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN last([1,2,3]) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN abs(-5) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN ceil(4.2) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN floor(4.8) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN round(4.5) AS result'
);
-- round(x, precision) rounds to that many decimal places.
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN round(3.14159, 2) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN round(3.14159, 4) AS result'
);
-- Negative precision rounds left of the decimal point.
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN round(123.456, -2) AS result'
);
-- round(x, precision, mode) — mode is accepted for compatibility.
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN round(2.5, 0, ''HALF_UP'') AS result'
);
-- Only the whole name HALF_UP is the implemented mode: an empty mode or a
-- prefix of it is another mode, and says so.
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN round(2.5, 0, '''') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN round(2.5, 0, ''HALF'') AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN sqrt(16) AS result'
);
-- power / pow function (the ^ operator works as well; this tests the
-- function-call form).
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN power(2, 10) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN pow(2, 0.5) AS result'
);
-- weekday is an alias for dayOfWeek (used by some Cypher dialects).
SELECT pdb_cypher('RETURN date(''2026-01-15'').weekday AS wd, date(''2026-01-15'').dayOfWeek AS dow');

-- split with an empty delimiter splits into single characters, as in
-- Neo4j.
SELECT pdb_cypher('RETURN split(''hello'', '''') AS chars');
SELECT pdb_cypher('RETURN split('''', '''') AS empty');

-- A float is written as the shortest decimal that reads back as the same
-- value: toString(3.14) is "3.14", not "3.1400000000000001".
SELECT pdb_cypher('RETURN toString(3.14) AS s');
SELECT pdb_cypher('RETURN toString(0.1) AS s');
SELECT pdb_cypher('RETURN toString(1.5) AS s');
SELECT pdb_cypher('RETURN ''pi='' + 3.14 AS s');

-- sqrt(-1), log(-1) and 0.0 / 0.0 return NaN; 1e308 * 10 overflows to
-- Infinity.  Both are values, as in Neo4j, shown in the result as
-- PostgreSQL's numeric words (not strict JSON).
SELECT pdb_cypher('RETURN sqrt(-1) AS r');
SELECT pdb_cypher('RETURN log(-1) AS r');
SELECT pdb_cypher('RETURN 1e308 * 10 AS r');
SELECT pdb_cypher('RETURN 0.0 / 0.0 AS r');

-- A float divided by zero follows IEEE 754 as Java's doubles do in Neo4j:
-- an infinity of the dividend's sign, NaN for 0.0 / 0.0, and a float
-- remainder by zero is NaN.
SELECT pdb_cypher('RETURN 1.0 / 0 AS p, -1.0 / 0 AS m, 1 / 0.0 AS q, 0.0 / 0.0 AS n, 1.0 % 0 AS r, 5.5 % 0.0 AS r2');
-- An unaliased column keeps the float as written (Neo4j names it "1.0 / 0").
SELECT pdb_cypher('RETURN 1.0 / 0, 2.0 * 3');
-- toFloat takes the words Java's Double.parseDouble takes ("NaN",
-- "Infinity", a sign before it) and a number past the double range; the C
-- spellings "inf", "nan" and "infinity" are no number to Neo4j.
SELECT pdb_cypher('RETURN toFloat(''Infinity'') AS a, toFloat(''-Infinity'') AS b, toFloat('' +Infinity '') AS c, toFloat(''NaN'') AS d, toFloat(''1e400'') AS e, toFloat(''-1e400'') AS f');
SELECT pdb_cypher('RETURN toFloat(''inf'') AS a, toFloat(''nan'') AS b, toFloat(''infinity'') AS c, toFloat(''INFINITY'') AS d, toFloatOrNull(''-inf'') AS e');
-- An infinity carried through WITH compares, sorts, converts and prints as
-- a float past every finite number.
SELECT pdb_cypher('WITH 1.0 / 0 AS x RETURN x > 1.7976931348623157e308 AS gt, -x < -1e308 AS lt, x = x AS eq, x = 1.0 / 0 AS same, toInteger(x) AS ti, toInteger(-x) AS tm, toIntegerOrNull(x) AS tn, toString(x) AS s, toString(-x) AS sm, toString(0.0 / 0.0) AS sn, round(x) AS r, abs(-x) AS a, isNaN(x) AS nan');
SELECT pdb_cypher('UNWIND [1.0, 1.0 / 0, -1.0 / 0, 0.5, -3] AS x RETURN x ORDER BY x');
SELECT pdb_cypher('RETURN [1.0 / 0, 0.0 / 0.0, -1.0 / 0] AS l, {a: -1.0 / 0} AS m');
SELECT pdb_cypher('RETURN 1.0 / 0 IN [1.0 / 0] AS i, 0.0 / 0.0 IN [0.0 / 0.0] AS n');
-- A SQL caller reads one as float8 through the text of its value.
SELECT (r->>'p')::float8 AS p, (r->>'m')::float8 AS m, (r->>'n')::float8 AS n
FROM pdb_cypher('RETURN 1.0 / 0 AS p, -1.0 / 0 AS m, 0.0 / 0.0 AS n') r;

-- ^ is left-associative per openCypher TCK: 2^3^2 = (2^3)^2 = 8^2 = 64.
SELECT pdb_cypher('RETURN 2 ^ 3 ^ 2 AS r');
SELECT pdb_cypher('RETURN 2 ^ (3 ^ 2) AS r');
SELECT pdb_cypher('RETURN (2 ^ 3) ^ 2 AS r');

-- Unicode-aware string functions: size/length count code points
-- (not bytes) and toupper/tolower handle multi-byte casing.
SELECT pdb_cypher('RETURN size(''héllo'') AS sz');
SELECT pdb_cypher('RETURN size(''日本語'') AS sz');
SELECT pdb_cypher('RETURN length(''héllo'') AS sz');
SELECT pdb_cypher('RETURN toupper(''héllo'') AS u');
SELECT pdb_cypher('RETURN tolower(''HÉLLO'') AS l');

-- substring/left/right operate on code points, not bytes.
SELECT pdb_cypher('RETURN substring(''héllo world'', 0, 5) AS s');
SELECT pdb_cypher('RETURN substring(''héllo world'', 6) AS s');
SELECT pdb_cypher('RETURN left(''héllo'', 2) AS l, right(''héllo'', 2) AS r');
SELECT pdb_cypher('RETURN left(''日本語'', 1) AS l, right(''日本語'', 1) AS r, substring(''日本語'', 1, 1) AS s');

-- reverse() preserves multi-byte sequences.
SELECT pdb_cypher('RETURN reverse(''héllo'') AS r');
SELECT pdb_cypher('RETURN reverse(''日本語'') AS r');

-- split with empty delimiter walks by code point.
SELECT pdb_cypher('RETURN split(''héllo'', '''') AS chars');
SELECT pdb_cypher('RETURN split(''日本語'', '''') AS chars');

-- properties(n) returns the node's own properties, without the keys the
-- engine uses to represent a node (_id, _labels, ...), as Neo4j does.  A
-- map literal passes through unchanged.  properties(r) of a relationship
-- returns its own properties the same way.
SELECT pdb_cypher('CREATE (n:PropsTest {a:1, b:2}) RETURN properties(n) AS p');
SELECT pdb_cypher('MATCH (n:PropsTest) CREATE (n)-[:LINK {w: 5, since: 2020}]->(:PropsTarget {c: 3})');
SELECT pdb_cypher('MATCH (n:PropsTest)-[r:LINK]->() WITH n, r RETURN properties(n) AS np, properties(r) AS rp LIMIT 1');
SELECT pdb_cypher('RETURN properties({x:1, y:2}) AS p');
SELECT pdb_cypher('MATCH (n:PropsTest) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:PropsTarget) DETACH DELETE n');

-- A dotted function name (apoc.text.join, apoc.map.merge) parses even
-- when a later segment is a Cypher keyword such as merge, return or with;
-- whether it runs depends on whether the name is registered.  These
-- calls check that two-segment names run.
SELECT pdb_cypher('RETURN coll.distinct([1,2,2,3]) AS r');
SELECT pdb_cypher('RETURN coll.sort([3,1,2]) AS r');
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN range(1, 5) AS result'
);
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN coalesce(null, ''fallback'') AS result'
);

-- ==============================================================================
-- Scalar MAX/MIN/CLAMP functions
-- ==============================================================================
SELECT pdb_max(3, 7);
SELECT pdb_min(3, 7);
SELECT pdb_max(-5, 0);
SELECT pdb_max('apple'::text, 'banana'::text);
SELECT pdb_clamp(15, 0, 10);
SELECT pdb_clamp(5, 0, 10);
SELECT pdb_clamp(-5, 0, 10);
SELECT pdb_max(NULL::numeric, 5);

-- ==============================================================================
-- Bitwise operators
-- ==============================================================================
SELECT pdb_bitwise_and(12, 10);
SELECT pdb_bitwise_or(12, 10);
SELECT pdb_bitwise_xor(12, 10);
SELECT pdb_bitwise_not(0) = -1 AS bitwise_not_zero;
SELECT pdb_bitwise_shift_left(1, 3);
SELECT pdb_bitwise_shift_right(8, 2);
SELECT pdb_has_flag(7, 4);
SELECT pdb_has_flag(5, 2);
SELECT pdb_set_flag(1, 4);
SELECT pdb_clear_flag(7, 2);

-- ==============================================================================
-- Random functions
-- ==============================================================================
SELECT pdb_rand() BETWEEN 0 AND 1 AS rand_in_range;
SELECT pdb_rand(42) = pdb_rand(42) AS seeded_reproducible;
SELECT array_length(pdb_shuffle(ARRAY['a','b','c','d'], 42), 1) AS shuffle_preserves_count;

-- ==============================================================================
-- List/string conversion functions
-- ==============================================================================
SELECT pdb_string_to_list('a,b,c', ',');
SELECT pdb_string_to_int_list('1,2,3', ',');
SELECT pdb_string_to_float_list('1.1,2.2,3.3', ',');
SELECT pdb_json_to_text_list('["a","b","c"]'::jsonb);
SELECT pdb_json_to_float_list('[1.1,2.2,3.3]'::jsonb);

-- ==============================================================================
-- String search functions
-- ==============================================================================
SELECT pdb_string_find('hello world', 'world');
SELECT pdb_string_find_last('hello world hello', 'hello');
SELECT pdb_string_find_all('abcabc', 'bc');

-- ==============================================================================
-- String predicate functions
-- ==============================================================================
SELECT pdb_str_starts_with('hello world', 'hello');
SELECT pdb_str_ends_with('hello world', 'world');
SELECT pdb_str_contains('hello world', 'lo wo');
SELECT pdb_str_starts_with('hello', 'xyz');
SELECT pdb_str_ends_with('hello', 'xyz');
SELECT pdb_str_contains('hello', 'xyz');

-- ==============================================================================
-- Base conversion functions
-- ==============================================================================
SELECT pdb_to_binary(42);
SELECT pdb_to_octal(8);
SELECT pdb_from_binary('101010');
SELECT pdb_from_hex('ff');
SELECT pdb_from_octal('10');
SELECT pdb_convert_base(255::bigint, 16);

-- ==============================================================================
-- Math aggregate functions
-- ==============================================================================
SELECT pdb_math_median(ARRAY[1.0,2.0,3.0,4.0,5.0]);

-- ==============================================================================
-- Hash/fingerprint functions
-- ==============================================================================
SELECT length(pdb_md5('hello')) > 0 AS md5_works;
-- pdb_sha256 and pdb_sha1 use pgcrypto's digest().
SELECT length(pdb_sha256('hello'::text)) > 0 AS sha256_works;
SELECT length(pdb_sha1('hello'::text)) > 0 AS sha1_works;
SELECT pdb_map_hash('{"a":1,"b":2}'::jsonb) = pdb_map_hash('{"b":2,"a":1}'::jsonb) AS map_hash_order_independent;

-- ==============================================================================
-- Seedable random functions
-- ==============================================================================
SELECT pdb_seeded_random(0.5) BETWEEN 0 AND 1 AS seeded_in_range;
SELECT pdb_seeded_random(0.123) = pdb_seeded_random(0.123) AS seeded_reproducible;

-- toIntegerOrNull / toFloatOrNull
SELECT * FROM pdb_cypher('RETURN toIntegerOrNull(42) AS v');
SELECT * FROM pdb_cypher('RETURN toIntegerOrNull("123") AS v');
SELECT * FROM pdb_cypher('RETURN toIntegerOrNull("abc") AS v');
SELECT * FROM pdb_cypher('RETURN toIntegerOrNull(null) AS v');
SELECT * FROM pdb_cypher('RETURN toFloatOrNull("3.14") AS v');
SELECT * FROM pdb_cypher('RETURN toFloatOrNull("abc") AS v');

-- aggregate functions on lists
SELECT * FROM pdb_cypher('RETURN avg([3,6,8,9]) AS result');
SELECT * FROM pdb_cypher('RETURN sum([1,2,3,4]) AS result');
SELECT * FROM pdb_cypher('RETURN min([5,2,8,1]) AS result');
SELECT * FROM pdb_cypher('RETURN max([5,2,8,1]) AS result');

-- nullif function
SELECT * FROM pdb_cypher('RETURN nullif(1, 1) AS r');
SELECT * FROM pdb_cypher('RETURN nullif(1, 2) AS r');
SELECT * FROM pdb_cypher('RETURN nullif("hello", "hello") AS r');

-- type casting with ::
SELECT * FROM pdb_cypher('RETURN 3.7::int AS val');
-- Each of the next three differs from the statement above only inside a
-- cast, which the plan-cache fingerprint does not describe.  A statement
-- the fingerprint cannot describe shares a cached plan only with its own
-- text, so none of the three is served the plan above (which answers 3).
SELECT * FROM pdb_cypher('RETURN "3.14"::float AS val');
SELECT * FROM pdb_cypher('RETURN "42"::int AS val');
SELECT * FROM pdb_cypher('RETURN 42::string AS val');

-- date/time constructors.  time() takes the session's time zone offset,
-- so the zone is pinned to one without daylight saving time.
SELECT * FROM pdb_cypher('RETURN date("2024-06-15") AS d');
SELECT * FROM pdb_cypher('RETURN datetime("2024-06-15T14:30:00") AS dt');
SET timezone = 'Etc/GMT+7';
SELECT * FROM pdb_cypher('RETURN time("14:30:00") AS t');
RESET timezone;

-- pdb_temporal_diff and pdb_temporal_type
SELECT pdb_temporal_diff('2024-06-15'::timestamp, '2024-01-01'::timestamp) IS NOT NULL AS diff_ok;
SELECT pdb_temporal_type('2024-06-15') AS temporal_type;

-- ==============================================================================
-- Aggregate GROUP BY functions
-- ==============================================================================
CREATE TEMP TABLE _test_agg_1521 (id serial, category text, value float8);
INSERT INTO _test_agg_1521 (category, value) VALUES ('A',10),('A',20),('B',30),('B',40),('B',50);
SELECT count(*) AS group_count FROM pdb_agg_mean_by_group('_test_agg_1521', 'value', 'category');
SELECT count(*) AS stats_count FROM pdb_agg_stats_by_group('_test_agg_1521', 'value', 'category');
DROP TABLE _test_agg_1521;

-- ==============================================================================
-- Neo4j-compatible built-in functions
-- ==============================================================================

-- randomUUID: returns a valid UUID string
SELECT * FROM pdb_cypher('RETURN randomUUID() AS uuid') AS t(uuid jsonb) WHERE (uuid::jsonb)->>'uuid' IS NOT NULL LIMIT 1;

-- char: Unicode code point to character
SELECT * FROM pdb_cypher('RETURN char(65) AS ch');

-- characterLength: string length
SELECT * FROM pdb_cypher('RETURN characterLength(''hello'') AS len');

-- valueType: type introspection
SELECT * FROM pdb_cypher('RETURN valueType(42) AS t');
SELECT * FROM pdb_cypher('RETURN valueType(3.14) AS t');
SELECT * FROM pdb_cypher('RETURN valueType(''text'') AS t');
SELECT * FROM pdb_cypher('RETURN valueType(true) AS t');
SELECT * FROM pdb_cypher('RETURN valueType(null) AS t');
SELECT * FROM pdb_cypher('RETURN valueType([1,2,3]) AS t');
SELECT * FROM pdb_cypher('RETURN valueType({a: 1}) AS t');

-- normalize: NFC Unicode normalization
SELECT * FROM pdb_cypher('RETURN normalize(''hello'') AS n');

-- ==============================================================================
-- Cypher Index DDL
-- ==============================================================================

-- CREATE INDEX declares the store's own index: a typed column whose kind the next
-- build settles, and its value-sorted pairs.  No PostgreSQL index is built.
SELECT r::text AS created FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestLabel) ON (n.email)') r;
SELECT node_type, prop_key, index_type, owning_constraint, index_name ~ '^index_[0-9a-f]{8}$' AS named
  FROM pdb_store_node_indexes WHERE node_type = 'IdxTestLabel';
SELECT node_type, prop_key, kind FROM pdb_store_node_columns WHERE node_type = 'IdxTestLabel';
SELECT EXISTS(
    SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_prop_IdxTestLabel_email'
) AS index_created;

-- A repeat is an error.  IF NOT EXISTS does nothing when an index with the
-- same definition, or with the same name, already exists.
SELECT * FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestLabel) ON (n.email)');
SELECT r::text AS repeat_skipped FROM pdb_cypher('CREATE INDEX IF NOT EXISTS FOR (n:IdxTestLabel) ON (n.email)') r;
SELECT r::text AS created FROM pdb_cypher('CREATE TEXT INDEX idx_test_bio FOR (n:IdxTestLabel) ON (n.bio)') r;
SELECT * FROM pdb_cypher('CREATE INDEX idx_test_bio FOR (n:IdxTestLabel) ON (n.other)');
SELECT r::text AS name_skipped FROM pdb_cypher('CREATE INDEX idx_test_bio IF NOT EXISTS FOR (n:IdxTestLabel) ON (n.other)') r;
SELECT prop_key, index_type FROM pdb_store_node_indexes WHERE node_type = 'IdxTestLabel' ORDER BY 1;

-- An index the store cannot hold (a point index, more than one property, a
-- relationship property) is refused with an error that says so.
SELECT * FROM pdb_cypher('CREATE POINT INDEX FOR (n:IdxTestLabel) ON (n.at)');
SELECT * FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestLabel) ON (n.a, n.b)');
SELECT * FROM pdb_cypher('CREATE INDEX FOR ()-[r:IDX_T]-() ON (r.a)');

-- SHOW INDEXES returns a row per index, in state POPULATING until a store
-- build writes it.
SELECT r->>'name' = 'idx_test_bio' AS bio, r->>'state' AS state, r->>'type' AS type, r->'labelsOrTypes' AS on_label
  FROM pdb_cypher('SHOW INDEXES') r WHERE r->'properties' = '["bio"]';
SELECT count(*) AS rows_per_index FROM pdb_cypher('SHOW INDEXES WHERE ''IdxTestLabel'' IN labelsOrTypes');

-- A store build settles the column's kind from the values: str for strings,
-- int64 for integers, and the index goes ONLINE.  A property with no values,
-- with mixed types or with floats keeps the kind auto and stays POPULATING;
-- a lookup on it scans, and answers the same.
SELECT count(*) FROM pdb_cypher('CREATE (:IdxTestKind {s: ''a'', i: 1, mixed: 1, f: 1.5}), (:IdxTestKind {s: ''b'', i: 2, mixed: ''x'', f: 2.5})');
SELECT count(*) FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestKind) ON (n.s)');
SELECT count(*) FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestKind) ON (n.i)');
SELECT count(*) FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestKind) ON (n.mixed)');
SELECT count(*) FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestKind) ON (n.f)');
SELECT count(*) FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestKind) ON (n.none)');
SELECT r->>'name' <> '' AS named, r->>'state' AS state FROM pdb_cypher('SHOW INDEXES WHERE ''IdxTestKind'' IN labelsOrTypes') r LIMIT 1;
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT prop_key, kind FROM pdb_store_node_columns WHERE node_type = 'IdxTestKind' ORDER BY 1;
SELECT r->'properties' ->> 0 AS prop, r->>'state' AS state
  FROM pdb_cypher('SHOW INDEXES WHERE ''IdxTestKind'' IN labelsOrTypes') r ORDER BY 1;
SELECT pdb_store_node_index_online('IdxTestKind', 's') AS s_online,
       pdb_store_node_index_online('IdxTestKind', 'mixed') AS mixed_online;

-- An index row whose property has no typed column (an owner's direct write,
-- or a restore that lost the column's row) can never come online: SHOW
-- INDEXES lists it FAILED and says why, and a build leaves it so.
INSERT INTO pdb_store_node_indexes (node_type, prop_key, index_name)
VALUES ('IdxTestKind', 'orphan', 'idx_test_orphan');
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT r->>'state' AS state, r->>'populationPercent' AS pct,
       r->>'failureMessage' LIKE '%no typed column%' AS says_why
  FROM pdb_cypher('SHOW INDEXES YIELD name, state, populationPercent, failureMessage WHERE name = ''idx_test_orphan''') r;
SELECT count(*) AS failed_others
  FROM pdb_cypher('SHOW INDEXES WHERE state = ''FAILED'' AND name <> ''idx_test_orphan''') r;
SELECT * FROM pdb_cypher('DROP INDEX idx_test_orphan');
SELECT count(*) AS orphan_left FROM pdb_store_node_indexes WHERE prop_key = 'orphan';

-- A lookup reads the index's value-sorted pairs from the store, and the
-- same rows come back through Cypher for a string, an integer and a value
-- no node holds.
SELECT * FROM pdb_store_node_lookup('IdxTestKind', 's', 'b') id WHERE id IS NOT NULL;
SELECT r::text FROM pdb_cypher('MATCH (n:IdxTestKind {s: ''b''}) RETURN n.i AS i') r;
SELECT r::text FROM pdb_cypher('MATCH (n:IdxTestKind {i: 1}) RETURN n.s AS s') r;
SELECT count(*) AS none FROM pdb_cypher('MATCH (n:IdxTestKind {s: ''zz''}) RETURN n');

-- The logged SQL shows the lookup on s reads the index's pairs; the key
-- mixed has no pairs, so its lookup scans and finds the same row.
SELECT (regexp_match(pdb_graph_store_info(), 'node_pairs=(\d+)'))[1]::int AS pairs_written;
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT count(*) AS by_index FROM pdb_cypher('MATCH (n:IdxTestKind {s: ''b''}) RETURN n');
SELECT count(*) AS by_scan FROM pdb_cypher('MATCH (n:IdxTestKind {mixed: ''x''}) RETURN n');
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;

-- A role that a row-security policy restricts finds no hidden node through
-- an index, sees the index as not online, and cannot create an index.
SET client_min_messages = warning;
DROP ROLE IF EXISTS idx_test_tenant;
RESET client_min_messages;
BEGIN;
CREATE ROLE idx_test_tenant NOLOGIN;
SELECT pdb_grant_tenant_access('idx_test_tenant') IS NOT NULL AS granted;
CREATE POLICY idx_test_policy ON pdb_nodes TO idx_test_tenant
    USING (node_type <> 'IdxTestKind' OR properties ->> 's' = 'a');
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
SET LOCAL ROLE idx_test_tenant;
SELECT count(*) AS hidden FROM pdb_cypher('MATCH (n:IdxTestKind {s: ''b''}) RETURN n');
SELECT count(*) AS own FROM pdb_cypher('MATCH (n:IdxTestKind {s: ''a''}) RETURN n');
SELECT pdb_store_node_index_online('IdxTestKind', 's') AS online_for_a_tenant;
SAVEPOINT tenant_declares;
SELECT * FROM pdb_cypher('CREATE INDEX FOR (n:IdxTestKind) ON (n.tenant_key)');
ROLLBACK TO SAVEPOINT tenant_declares;
RESET ROLE;
ROLLBACK;

-- A uniqueness constraint declares its index, DROP INDEX is refused for it, and
-- DROP CONSTRAINT takes it; a composite key declares none
SELECT count(*) FROM pdb_cypher('CREATE CONSTRAINT idx_test_uq FOR (n:IdxTestUq) REQUIRE n.k IS UNIQUE');
SELECT count(*) FROM pdb_cypher('CREATE CONSTRAINT idx_test_uq2 FOR (n:IdxTestUq) REQUIRE (n.a, n.b) IS UNIQUE');
SELECT prop_key, index_name, owning_constraint FROM pdb_store_node_indexes WHERE node_type = 'IdxTestUq';
SELECT r->>'name' AS name, r->>'owningConstraint' AS owner FROM pdb_cypher('SHOW INDEXES YIELD * WHERE ''IdxTestUq'' IN labelsOrTypes RETURN name, owningConstraint') r;
SELECT * FROM pdb_cypher('DROP INDEX idx_test_uq');
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT idx_test_uq');
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT idx_test_uq2');
SELECT count(*) AS left_behind FROM pdb_store_node_indexes WHERE node_type = 'IdxTestUq';

-- DROP INDEX removes a declared one; the typed column stays
SELECT count(*) FROM pdb_cypher('DROP INDEX idx_test_bio');
SELECT prop_key FROM pdb_store_node_indexes WHERE node_type = 'IdxTestLabel' ORDER BY 1;
SELECT prop_key FROM pdb_store_node_columns WHERE node_type = 'IdxTestLabel' ORDER BY 1;

-- A missing index is an error
SELECT * FROM pdb_cypher('DROP INDEX idx_pdb_prop_IdxTestLabel_email');
SELECT NOT EXISTS(
    SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_prop_IdxTestLabel_email'
) AS index_absent;

-- DROP INDEX IF EXISTS raises no error when the index is missing
SELECT * FROM pdb_cypher('DROP INDEX idx_pdb_prop_IdxTestLabel_email IF EXISTS');

-- SHOW INDEXES runs without error
SELECT count(*) >= 0 AS show_indexes_ok FROM pdb_cypher('SHOW INDEXES');  -- always-true: the statement runs; which indexes exist is the earlier sections' to say

-- ==============================================================================
-- Scalar and predicate functions
-- ==============================================================================

-- haversin(x) -> (1 - cos(x)) / 2
SELECT pdb_cypher('RETURN haversin(0) AS h0, haversin(1.0) AS h1');

-- degrees(radians) -> converts radians to degrees
SELECT pdb_cypher('RETURN degrees(3.141592653589793) AS d');

-- radians(degrees) -> converts degrees to radians
SELECT pdb_cypher('RETURN radians(180) AS r');

-- Hyperbolic trig functions
SELECT pdb_cypher('RETURN cosh(0) AS c0, cosh(1) AS c1');
SELECT pdb_cypher('RETURN sinh(0) AS s0, sinh(1) AS s1');
SELECT pdb_cypher('RETURN tanh(0) AS t0, tanh(1) AS t1');
SELECT pdb_cypher('RETURN cot(1) AS c1');
SELECT pdb_cypher('RETURN coth(1) AS c1');

-- Null handling for hyperbolic functions
SELECT pdb_cypher('RETURN cosh(null) AS c, sinh(null) AS s, tanh(null) AS t, cot(null) AS ct, coth(null) AS cth');

-- ==============================================================================
-- IS :: TYPE predicate expressions
-- ==============================================================================

-- Basic type checks
SELECT pdb_cypher('RETURN 42 IS :: INTEGER AS i, ''hello'' IS :: STRING AS s, true IS :: BOOLEAN AS b');
SELECT pdb_cypher('RETURN 3.14 IS :: FLOAT AS f, [1,2] IS :: LIST AS l, {a: 1} IS :: MAP AS m');

-- Negative checks
SELECT pdb_cypher('RETURN ''hello'' IS :: INTEGER AS si, 42 IS :: STRING AS is2, true IS :: FLOAT AS bf');

-- IS NOT :: TYPE
SELECT pdb_cypher('RETURN 42 IS NOT :: STRING AS ns, ''hello'' IS NOT :: INTEGER AS ni');

-- INTEGER vs FLOAT distinction
SELECT pdb_cypher('RETURN 3.14 IS :: INTEGER AS fi, 3.0 IS :: INTEGER AS ti');

-- Null handling
SELECT pdb_cypher('RETURN null IS :: NULL AS nn, null IS :: INTEGER AS ni, null IS :: STRING AS ns');

-- In WHERE clause
SELECT pdb_cypher('WITH 42 AS val WHERE val IS :: INTEGER RETURN val AS result');
SELECT pdb_cypher('WITH ''text'' AS val WHERE val IS NOT :: INTEGER RETURN val AS result');

-- ==============================================================================
-- IS NORMALIZED / IS NOT NORMALIZED
-- ==============================================================================

-- NFC-normalized ASCII string
SELECT pdb_cypher('RETURN ''hello'' IS NORMALIZED AS n');

-- IS NOT NORMALIZED on normal string
SELECT pdb_cypher('RETURN ''hello'' IS NOT NORMALIZED AS n');

-- Null handling
SELECT pdb_cypher('RETURN null IS NORMALIZED AS n');

-- In WHERE clause
SELECT pdb_cypher('WITH ''test'' AS s WHERE s IS NORMALIZED RETURN s AS result');

-- timestamp() returns the current time in epoch milliseconds; the test
-- checks only that it returns a value.
SELECT (pdb_cypher('RETURN timestamp() AS ts'))::jsonb->>'ts' IS NOT NULL AS has_timestamp;

-- isEmpty on empty list, non-empty list, empty string, non-empty string, empty map
SELECT pdb_cypher('RETURN isEmpty([]) AS el, isEmpty([1,2]) AS nel, isEmpty('''') AS es, isEmpty(''hello'') AS nes');
SELECT pdb_cypher('RETURN isEmpty({}) AS em');

-- startNode and endNode on relationships
SELECT pdb_cypher('CREATE (a:F1754Start {name: ''start''})-[r:F1754REL]->(b:F1754End {name: ''end''}) RETURN id(a) AS aid, id(b) AS bid');
SELECT pdb_cypher('MATCH (a:F1754Start)-[r:F1754REL]->(b:F1754End) RETURN startNode(r) AS sn, endNode(r) AS en, id(a) AS aid, id(b) AS bid');

-- elementId returns the node id as a string
SELECT pdb_cypher('MATCH (n:F1754Start) RETURN elementId(n) AS eid');

-- null handling
SELECT pdb_cypher('RETURN haversin(null) AS h, degrees(null) AS d, radians(null) AS r');
SELECT pdb_cypher('RETURN isEmpty(null) AS e, startNode(null) AS sn, endNode(null) AS en, elementId(null) AS eid');

-- Cleanup test data
DELETE FROM pdb_edges WHERE edge_type = 'F1754REL';
DELETE FROM pdb_nodes WHERE node_type IN ('F1754Start', 'F1754End');

-- ==============================================================================
-- Type conversion and duration functions
-- ==============================================================================

-- toStringOrNull
SELECT pdb_cypher('RETURN toStringOrNull(42) AS s1, toStringOrNull(true) AS s2, toStringOrNull(null) AS s3');

-- toString of a temporal value is its ISO 8601 text.
SELECT pdb_cypher('RETURN toString(date(''2026-01-15'')) AS s');
SELECT pdb_cypher('RETURN toString(datetime(''2026-01-15T10:30:00'')) AS s');
SELECT pdb_cypher('RETURN toString(duration({days: 7, hours: 3})) AS s');
SELECT pdb_cypher('RETURN toString(duration({years: 1, months: 2})) AS s');
SELECT pdb_cypher('RETURN toString(duration({hours: 5})) AS s');
SELECT pdb_cypher('RETURN toString(duration({})) AS s');

-- toBooleanList
SELECT pdb_cypher('RETURN toBooleanList([true, false, true]) AS bl');

-- toFloatList
SELECT pdb_cypher('RETURN toFloatList([1, 2, 3]) AS fl');

-- toIntegerList
SELECT pdb_cypher('RETURN toIntegerList([1.5, 2.7, 3.1]) AS il');

-- toStringList
SELECT pdb_cypher('RETURN toStringList([1, 2, 3]) AS sl');

-- duration.inDays between two dates
SELECT pdb_cypher('RETURN duration.inDays(date(''2024-01-01''), date(''2024-01-31'')) AS days');

-- duration.inMonths between two dates
SELECT pdb_cypher('RETURN duration.inMonths(date(''2024-01-01''), date(''2024-06-01'')) AS months');

-- duration.inSeconds between two datetimes
SELECT pdb_cypher('RETURN duration.inSeconds(datetime(''2024-01-01T00:00:00''), datetime(''2024-01-01T01:00:00'')) AS secs');

-- null handling for duration functions
SELECT pdb_cypher('RETURN duration.inDays(null, date(''2024-01-01'')) AS d, duration.inMonths(null, null) AS m, duration.inSeconds(null, null) AS s');

-- ==============================================================================
-- String || operator for concatenation (GQL/Cypher 25)
-- ==============================================================================

-- String concatenation
SELECT pdb_cypher('RETURN ''hello'' || '' world'' AS result');

-- String concat with numbers (auto-coerce to string)
SELECT pdb_cypher('RETURN ''count: '' || 42 AS result');

-- List concatenation
SELECT pdb_cypher('RETURN [1, 2] || [3, 4] AS result');

-- List append scalar
SELECT pdb_cypher('RETURN [1, 2] || 3 AS result');

-- Scalar prepend to list
SELECT pdb_cypher('RETURN 0 || [1, 2] AS result');

-- Empty list concat
SELECT pdb_cypher('RETURN [] || [1, 2] AS result');

-- Chained concat
SELECT pdb_cypher('RETURN ''a'' || ''b'' || ''c'' AS result');

-- || mixed with the + operator
SELECT pdb_cypher('RETURN (''x'' + ''y'') || ''z'' AS result');

-- ==============================================================================
-- Collection utility functions: coll.*
-- ==============================================================================

-- coll.distinct removes duplicates
SELECT pdb_cypher('RETURN coll.distinct([1, 2, 2, 3, 1, 3]) AS result');

-- coll.distinct with strings
SELECT pdb_cypher('RETURN coll.distinct([''a'', ''b'', ''a'', ''c'']) AS result');

-- coll.distinct over maps compares their contents: equal maps collapse to
-- one and different maps are kept.
SELECT pdb_cypher('RETURN coll.distinct([{a:1}, {a:2}, {a:1}]) AS result');

-- coll.distinct over nested arrays
SELECT pdb_cypher('RETURN coll.distinct([[1,2], [3,4], [1,2]]) AS result');

-- coll.indexOf with object value (structural match)
SELECT pdb_cypher('RETURN coll.indexOf([{a:1}, {a:2}, {a:3}], {a:2}) AS result');

-- coll.flatten nested arrays
SELECT pdb_cypher('RETURN coll.flatten([[1, 2], [3, [4, 5]]]) AS result');

-- coll.flatten with depth limit
SELECT pdb_cypher('RETURN coll.flatten([[1, [2]], [3, [4]]], 1) AS result');

-- coll.indexOf finds first index
SELECT pdb_cypher('RETURN coll.indexOf([10, 20, 30, 20], 20) AS result');

-- coll.indexOf returns -1 when not found
SELECT pdb_cypher('RETURN coll.indexOf([1, 2, 3], 99) AS result');

-- coll.insert at position
SELECT pdb_cypher('RETURN coll.insert([1, 2, 3], 1, 99) AS result');

-- coll.insert at beginning
SELECT pdb_cypher('RETURN coll.insert([1, 2, 3], 0, 0) AS result');

-- coll.max returns largest
SELECT pdb_cypher('RETURN coll.max([5, 2, 8, 1, 9]) AS result');

-- coll.max with strings
SELECT pdb_cypher('RETURN coll.max([''apple'', ''banana'', ''cherry'']) AS result');

-- coll.min returns smallest
SELECT pdb_cypher('RETURN coll.min([5, 2, 8, 1, 9]) AS result');

-- coll.remove at index
SELECT pdb_cypher('RETURN coll.remove([1, 2, 3, 4], 2) AS result');

-- coll.sort ascending
SELECT pdb_cypher('RETURN coll.sort([3, 1, 4, 1, 5, 9]) AS result');

-- coll.sort strings
SELECT pdb_cypher('RETURN coll.sort([''banana'', ''apple'', ''cherry'']) AS result');

-- ==============================================================================
-- GQL-compliant function aliases
-- ==============================================================================

-- path_length: alias for length() on paths
SELECT pdb_cypher('CREATE (a:GqlAlias1776 {name: ''start''})-[:ROAD]->(b:GqlAlias1776 {name: ''mid''})-[:ROAD]->(c:GqlAlias1776 {name: ''end''})');
SELECT pdb_cypher('MATCH p = (a:GqlAlias1776 {name: ''start''})-[*]->(c:GqlAlias1776 {name: ''end''}) RETURN path_length(p) AS plen');

-- path_length on string (same as length on string)
SELECT pdb_cypher('RETURN path_length(''hello world'') AS result');

-- path_length on list (same as length on list)
SELECT pdb_cypher('RETURN path_length([1, 2, 3]) AS result');

-- char_length: alias for size() on strings
SELECT pdb_cypher('RETURN char_length(''hello'') AS result');

-- char_length on empty string
SELECT pdb_cypher('RETURN char_length('''') AS result');

-- char_length on list (same as size on list)
SELECT pdb_cypher('RETURN char_length([1, 2, 3, 4]) AS result');

-- Verify aliases match originals
SELECT pdb_cypher('RETURN char_length(''test'') = size(''test'') AS same');
SELECT pdb_cypher('RETURN path_length([1,2,3]) = length([1,2,3]) AS same');

-- Cleanup alias test data
DELETE FROM pdb_edges WHERE edge_type = 'ROAD';
DELETE FROM pdb_nodes WHERE node_type = 'GqlAlias1776';

-- ==============================================================================
-- Temporal format() function
-- ==============================================================================

-- format date with yyyy-MM-dd pattern
SELECT pdb_cypher('RETURN format(date(''2024-03-15''), ''yyyy-MM-dd'') AS result');

-- format date with custom pattern
SELECT pdb_cypher('RETURN format(date(''2024-12-25''), ''dd/MM/yyyy'') AS result');

-- format datetime with full pattern
SELECT pdb_cypher('RETURN format(datetime(''2024-03-15T14:30:45''), ''yyyy-MM-dd HH:mm:ss'') AS result');

-- format datetime time-only pattern
SELECT pdb_cypher('RETURN format(datetime(''2024-03-15T09:05:03''), ''HH:mm:ss'') AS result');

-- format duration with pattern
SELECT pdb_cypher('RETURN format(duration(''P2Y3M10DT5H30M15S''), ''yyyy years MM months dd days'') AS result');

-- format duration time components
SELECT pdb_cypher('RETURN format(duration(''PT12H45M30S''), ''HH:mm:ss'') AS result');

-- format with literal text preserved
SELECT pdb_cypher('RETURN format(date(''2024-07-04''), ''Date: yyyy/MM/dd'') AS result');

-- format null returns null
SELECT pdb_cypher('RETURN format(null, ''yyyy-MM-dd'') AS result');

-- ==============================================================================
-- Duration arithmetic: multiplication and division
-- ==============================================================================

-- duration * integer
SELECT pdb_cypher('RETURN duration(''P1D'') * 3 AS result');

-- duration * integer (days)
SELECT pdb_cypher('RETURN duration(''P2D'') * 5 AS result');

-- integer * duration (commutative)
SELECT pdb_cypher('RETURN 3 * duration(''P1D'') AS result');

-- duration / integer
SELECT pdb_cypher('RETURN duration(''PT6H'') / 2 AS result');

-- duration * float
SELECT pdb_cypher('RETURN duration(''PT10H'') * 1.5 AS result');

-- duration / float
SELECT pdb_cypher('RETURN duration(''P10D'') / 2.5 AS result');

-- duration with multiple components * integer
SELECT pdb_cypher('RETURN duration(''P1Y2M3DT4H5M6S'') * 2 AS result');

-- duration / 0 returns null
SELECT pdb_cypher('RETURN duration(''P1D'') / 0 AS result');

-- ==============================================================================
-- time() temporal constructor
-- ==============================================================================

-- time(string) parses ISO time
SET timezone = 'Etc/GMT+7';
SELECT pdb_cypher('RETURN time("14:30:00") AS t');
RESET timezone;

-- time(string) with timezone offset
SELECT pdb_cypher('RETURN time("09:15:30+05:30") AS t');

-- time({hour, minute, second}) constructs from map
SELECT pdb_cypher('RETURN time({hour: 10, minute: 30, second: 45}) AS t');

-- time({...}) with timezone in map
SELECT pdb_cypher('RETURN time({hour: 8, minute: 0, second: 0, timezone: "-05:00"}) AS t');

-- time() no-arg returns current time (check structure has all keys)
SELECT pdb_cypher('WITH time() AS t RETURN t.hour < 24 AND t.minute < 60 AND t.second < 60 AS valid');

-- A second with a fraction of a half or more stays that second: 600 ms
-- past 22:14:19 UTC is second 19, not 20 (the instant by arithmetic:
-- 1700000059 = 19675 days + 22 h + 14 min + 19 s).
SET TimeZone = 'UTC';
SELECT pdb_cypher('WITH datetime({epochMillis: 1700000059600}) AS d RETURN d.hour AS h, d.minute AS m, d.second AS s');
SELECT pdb_cypher('WITH datetime({epochSeconds: 1700000059.6}) AS d RETURN d.hour AS h, d.minute AS m, d.second AS s');
RESET TimeZone;

-- ==============================================================================
-- localdatetime() temporal constructor
-- ==============================================================================

-- localdatetime(string) parses ISO datetime
SELECT pdb_cypher('RETURN localdatetime("2024-06-15T09:30:00") AS ldt');

-- localdatetime({year, month, day, hour, minute, second}) from map
SELECT pdb_cypher('RETURN localdatetime({year: 2024, month: 12, day: 25, hour: 18, minute: 0, second: 0}) AS ldt');

-- localdatetime() no-arg returns current (check structure has all keys)
SELECT pdb_cypher('WITH localdatetime() AS ldt RETURN ldt.year > 2020 AND ldt.month <= 12 AND ldt.day <= 31 AND ldt.hour < 24 AS valid');

-- localdatetime(string) with date only (no time part)
SELECT pdb_cypher('RETURN localdatetime("2024-03-15") AS ldt');

-- localdatetime map with partial fields (defaults applied)
SELECT pdb_cypher('RETURN localdatetime({year: 2025, month: 1, day: 1}) AS ldt');

-- ==============================================================================
-- allReduce() predicate function
-- ==============================================================================

-- allReduce: running sum always <= 10 (true for [1,2,3])
SELECT pdb_cypher('RETURN allReduce(acc = 0, x IN [1, 2, 3] | acc + x, acc <= 10) AS result');

-- allReduce: running sum always <= 5 (false — sum reaches 6 at step 3)
SELECT pdb_cypher('RETURN allReduce(acc = 0, x IN [1, 2, 3] | acc + x, acc <= 5) AS result');

-- allReduce: empty list returns true (vacuous truth)
SELECT pdb_cypher('RETURN allReduce(acc = 0, x IN [] | acc + x, acc < 100) AS result');

-- allReduce: running product stays positive
SELECT pdb_cypher('RETURN allReduce(acc = 1, x IN [2, 3, 4] | acc * x, acc > 0) AS result');

-- allReduce: predicate uses iteration variable too
SELECT pdb_cypher('RETURN allReduce(acc = 0, x IN [1, 2, 3] | acc + x, x <= acc + x) AS result');

-- allReduce: predicate fails on first step
SELECT pdb_cypher('RETURN allReduce(acc = 100, x IN [1, 2, 3] | acc + x, acc < 50) AS result');

-- ==============================================================================
-- Extended temporal property accessors
-- ==============================================================================

-- .quarter: March -> Q1
SELECT pdb_cypher('RETURN date("2024-03-15").quarter AS q');

-- .quarter: October -> Q4
SELECT pdb_cypher('RETURN date("2024-10-01").quarter AS q');

-- .week: ISO week number
SELECT pdb_cypher('RETURN date("2024-01-01").week AS w');

-- .weekYear: ISO week-numbering year (Dec 30, 2024 is in ISO week year 2025)
SELECT pdb_cypher('RETURN date("2024-12-30").weekYear AS wy');

-- .ordinalDay: March 1 in leap year = day 61
SELECT pdb_cypher('RETURN date("2024-03-01").ordinalDay AS od');

-- .dayOfWeek: March 25, 2024 = Monday = 1
SELECT pdb_cypher('RETURN date("2024-03-25").dayOfWeek AS dow');

-- .dayOfQuarter: Feb 15 = day 46 of Q1
SELECT pdb_cypher('RETURN date("2024-02-15").dayOfQuarter AS doq');

-- Works on datetime too
SELECT pdb_cypher('RETURN datetime("2024-06-15T14:30:00").quarter AS q');

-- ==============================================================================
-- ==============================================================================
-- apoc.* compatibility functions.  These wrap built-in functions so
-- queries written for Neo4j with the APOC library run on PlexariDB.
-- ==============================================================================
SELECT pdb_cypher('RETURN apoc.text.join(["a","b","c"], "-") AS s');
SELECT pdb_cypher('RETURN apoc.text.lpad("x", 5, "0") AS s');
SELECT pdb_cypher('RETURN apoc.text.rpad("x", 5, "0") AS s');
SELECT pdb_cypher('RETURN apoc.text.capitalize("hello") AS s');
SELECT pdb_cypher('RETURN apoc.text.repeat("ab", 3) AS s');
SELECT pdb_cypher('RETURN apoc.text.replace("hello world", "o", "0") AS s');
SELECT pdb_cypher('RETURN apoc.text.replace("foo123bar", "[0-9]+", "#") AS s');
SELECT pdb_cypher('RETURN apoc.text.indexOf("hello world", "world") AS i');
SELECT pdb_cypher('RETURN apoc.text.indexOf("abcabc", "b", 2) AS i');
SELECT pdb_cypher('RETURN apoc.text.indexOf("xyz", "q") AS i');
-- The four-argument form searches within [from, to).
SELECT pdb_cypher('RETURN apoc.text.indexOf("abcabc", "b", 0, 3) AS i');
SELECT pdb_cypher('RETURN apoc.text.indexOf("abcabc", "b", 0, 1) AS i');
SELECT pdb_cypher('RETURN apoc.text.indexOf("abcabc", "b", 2, 6) AS i');
SELECT pdb_cypher('RETURN apoc.text.distance("kitten", "sitting") AS d');
SELECT pdb_cypher('RETURN apoc.text.distance("abc", "abc") AS d');
SELECT pdb_cypher('RETURN apoc.map.merge({a:1, b:2}, {b:3, c:4}) AS m');
SELECT pdb_cypher('RETURN apoc.coll.distinct([1,2,2,3]) AS r');

-- Cypher 5 / GQL-style aliases
SELECT pdb_cypher('RETURN btrim("  hi  ") AS r');
SELECT pdb_cypher('RETURN lower("HELLO") AS r');
SELECT pdb_cypher('RETURN upper("hello") AS r');
SELECT pdb_cypher('RETURN ceiling(1.2) AS r');
SELECT pdb_cypher('RETURN ln(1.0) AS r');
SELECT pdb_cypher('RETURN character_length("hello") AS r');

-- toIntegerList / toFloatList parse numeric strings
SELECT pdb_cypher('RETURN toIntegerList(["1","2","3"]) AS r');
SELECT pdb_cypher('RETURN toFloatList(["1.5","2.5"]) AS r');

-- duration.inDays — single-arg form extracts total days from a duration
SELECT pdb_cypher('RETURN duration.inDays(duration({days: 5})) AS r');
SELECT pdb_cypher('RETURN duration.inDays(duration({months: 2, days: 5})) AS r');

-- Niche apoc.* helpers
SELECT pdb_cypher('RETURN apoc.text.regexGroups("foo123 bar456", "([a-z]+)([0-9]+)") AS r');
SELECT pdb_cypher('RETURN apoc.text.regexGroups("nope", "xyz") AS r');
SELECT pdb_cypher('RETURN apoc.coll.zip([1,2,3], ["a","b","c"]) AS r');
SELECT pdb_cypher('RETURN apoc.coll.zip([1,2,3,4], ["a","b"]) AS r');
SELECT pdb_cypher('RETURN apoc.coll.union([1,2,3], [3,4,5]) AS r');
SELECT pdb_cypher('RETURN apoc.coll.intersection([1,2,3], [2,3,4]) AS r');
SELECT pdb_cypher('RETURN apoc.coll.subtract([1,2,3,4], [2,3]) AS r');
SELECT pdb_cypher('RETURN apoc.coll.contains([1,2,3], 2) AS r');
SELECT pdb_cypher('RETURN apoc.coll.contains([1,2,3], 99) AS r');
SELECT pdb_cypher('RETURN apoc.coll.toSet([1,2,2,3,3]) AS r');
SELECT pdb_cypher('RETURN apoc.coll.reverse([1,2,3]) AS r');
SELECT pdb_cypher('RETURN apoc.coll.sum([1,2,3,4]) AS r');
SELECT pdb_cypher('RETURN apoc.coll.avg([2,4,6,8]) AS r');
SELECT pdb_cypher('RETURN apoc.map.fromPairs([["a",1],["b",2]]) AS r');
SELECT pdb_cypher('RETURN apoc.map.values({a:1,b:2,c:3}, ["a","c","missing"]) AS r');
-- apoc.create.uuid is random, so the test checks only its length.
SELECT pdb_cypher('RETURN size(apoc.create.uuid()) AS len');
SELECT pdb_cypher('RETURN apoc.convert.toJson({a: 1, b: [2, 3]}) AS j');
SELECT pdb_cypher('RETURN apoc.convert.fromJson(''{"a":1,"b":2}'') AS o');
-- fromJsonMap requires a JSON object, and fromJsonList a JSON array.
SELECT pdb_cypher('RETURN apoc.convert.fromJsonMap(''{"a":1,"b":2}'') AS m');
SELECT pdb_cypher('RETURN apoc.convert.fromJsonMap(''[1,2,3]'') AS m');
SELECT pdb_cypher('RETURN apoc.convert.fromJsonList(''[1,2,3]'') AS l');
SELECT pdb_cypher('RETURN apoc.convert.fromJsonList(''{"a":1}'') AS l');

-- ==============================================================================
-- Chained comparisons:  1 < x < 10  desugars to (1 < x) AND (x < 10).
-- ==============================================================================
SELECT pdb_cypher('RETURN 1 < 2 < 3 AS r');
SELECT pdb_cypher('RETURN 1 < 5 < 3 AS r');
SELECT pdb_cypher('RETURN 1 = 1 = 1 AS r');
SELECT pdb_cypher('UNWIND range(1, 5) AS x WITH x WHERE 2 < x < 5 RETURN x');

-- ==============================================================================
-- Reserved words as map keys (Neo4j compat).  Identifiers like
-- match / return / with are accepted unquoted in {key: val} positions.
-- ==============================================================================
SELECT pdb_cypher('RETURN {return: 1, match: 2, with: 3} AS m');

-- ==============================================================================
-- Bare-pattern predicates in WHERE (Cypher 4 shorthand for EXISTS{}).
-- ==============================================================================
SELECT pdb_cypher('CREATE (a:BPP {n: "a"})-[:R]->(b:BPP {n: "b"})-[:R]->(c:BPP {n: "c"})');
SELECT pdb_cypher('MATCH (a:BPP {n:"a"}) WHERE (a)-[:R]->(:BPP {n:"b"}) RETURN a.n AS name');
SELECT pdb_cypher('MATCH (a:BPP) WHERE NOT (a)-[:NOSUCH]->() RETURN a.n AS name ORDER BY name');
SELECT pdb_cypher('MATCH (a:BPP {n:"a"}) WHERE (a)-[:R]->()-[:R]->() RETURN a.n AS name');
SELECT pdb_cypher('MATCH (n:BPP) DETACH DELETE n');

-- ==============================================================================
-- String slicing: "hello"[1..3] returns "el".  The range counts code
-- points and is half-open, as a list slice is.
-- ==============================================================================
SELECT pdb_cypher('RETURN "hello"[1..3] AS r');
SELECT pdb_cypher('RETURN "hello"[..2] AS r');
SELECT pdb_cypher('RETURN "hello"[2..] AS r');
SELECT pdb_cypher('RETURN "hello"[-3..] AS r');
SELECT pdb_cypher('RETURN "hello"[10..] AS r');
SELECT pdb_cypher('RETURN "café"[1..3] AS r');
SELECT pdb_cypher('RETURN ""[..1] AS r');

-- Cleanup; more cases follow on the empty graph
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_functions tests completed' as status;

-- characterLength counts characters, not bytes, as size and length do
SELECT pdb_cypher('RETURN characterLength("héllo") AS chars, size("héllo") AS sz');

-- apoc.agg.* functions run as aggregates
SELECT pdb_cypher('UNWIND [3,1,4,1,5] AS x RETURN apoc.agg.first(x) AS f, apoc.agg.last(x) AS l, apoc.agg.nth(x,2) AS n, apoc.agg.nth(x,-1) AS nl');
SELECT pdb_cypher('UNWIND [3,1,4,1,5] AS x RETURN apoc.agg.slice(x, 1, 3) AS s');
SELECT pdb_cypher('UNWIND [1,2,3,4] AS x RETURN apoc.agg.median(x) AS m');
SELECT pdb_cypher('UNWIND [2,3,4] AS x RETURN apoc.agg.product(x) AS p');
-- Over no rows, first returns null and product returns 0.0, as APOC does.
SELECT pdb_cypher('UNWIND [1,2] AS x WITH x WHERE x > 5 RETURN apoc.agg.first(x) AS f, apoc.agg.product(x) AS p');
SELECT pdb_cypher('UNWIND [1,2,3,4,5,6,7,8,9,10] AS x RETURN apoc.agg.percentiles(x) AS p');
SELECT pdb_cypher('UNWIND [1,2,3,4,5] AS x RETURN apoc.agg.statistics(x) AS st');
SELECT pdb_cypher('UNWIND [[1,"a"],[3,"b"],[3,"c"],[2,"d"]] AS p RETURN apoc.agg.maxItems(p[1], p[0]) AS v');
SELECT pdb_cypher('UNWIND [[1,"a"],[3,"b"],[3,"c"],[2,"d"]] AS p RETURN apoc.agg.minItems(p[1], p[0], 1) AS v');
SELECT pdb_cypher('UNWIND [["x",1],["x",2],["y",5]] AS p RETURN p[0] AS k, apoc.agg.product(p[1]) AS prod ORDER BY k');

-- btrim, ltrim and rtrim take an optional set of characters to trim, as in
-- Neo4j 5.
SELECT pdb_cypher('RETURN btrim("xxaxx", "x") AS b, ltrim("xxaxx", "x") AS l, rtrim("xxaxx", "x") AS r');
SELECT pdb_cypher('RETURN trim("  pad  ") AS t1, btrim("  pad  ") AS t2');
SELECT pdb_cypher('RETURN btrim("zyxabczyx", "xyz") AS multi');

-- Integer division or modulo by zero raises, as Neo4j's ArithmeticError does.
SELECT pdb_cypher('RETURN 1/0 AS x');
SELECT pdb_cypher('RETURN 1 % 0 AS x');
-- Float 0.0/0.0 is NaN, and NaN = NaN is false.
SELECT pdb_cypher('RETURN 0.0/0.0 = 0.0/0.0 AS nan_neq');
-- A FLOAT with a whole value divides as a FLOAT wherever it comes from (a
-- variable, a list, a parameter, a stored property, a function), an
-- INTEGER as an INTEGER.
SELECT pdb_cypher('WITH 3.0 AS x, 3 AS y RETURN x / 2 AS xf, y / 2 AS yi, x % 2 AS mf, x * 2 AS pf');
SELECT pdb_cypher('UNWIND [3.0, 4] AS x RETURN x / 2 AS q');
SELECT pdb_cypher('WITH $x AS x, $y AS y RETURN x / 2 AS xf, y / 2 AS yi', '{"x": 3.0, "y": 3}');
SELECT pdb_cypher('CREATE (n:V90Float {v: 3.0, i: 3}) RETURN n.v / 2 AS vf, n.i / 2 AS vi');
SELECT pdb_cypher('MATCH (n:V90Float) RETURN n.v / 2 AS vf, n.i / 2 AS vi');
SELECT pdb_cypher('MATCH (n:V90Float) DETACH DELETE n');
SELECT pdb_cypher('RETURN round(150000.0) / 1000000 AS r, abs(-3.0) / 2 AS af, abs(-3) / 2 AS ai, sqrt(9.0) / 2 AS s');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x WITH sum(x) AS s, avg(x) AS a RETURN s / 2 AS si, a / 2 AS af');

-- CALL ... YIELD on a procedure written in SQL, over a graph with no
-- relationships: it warns and returns no rows.
SELECT pdb_cypher('CALL pdb.degree_centrality("both", 3) YIELD node_id, degree_score RETURN degree_score LIMIT 1');
-- A YIELD name the procedure does not return is refused before it runs,
-- though the call would return no rows: called alone, after an UNWIND of
-- nothing (no input row ever reaches it), and under an alias.
SELECT pdb_cypher('CALL pdb.degree_centrality("both", 3) YIELD node_id, centrality RETURN node_id');
SELECT pdb_cypher('UNWIND [] AS x CALL pdb.degree_centrality("both", 3) YIELD bogus RETURN bogus');
SELECT pdb_cypher('CALL pdb.degree_centrality("both", 3) YIELD node_id AS n, nope AS d RETURN n');
-- With relationships it answers: a hub with three spokes ranks first.  A
-- YIELD of a column the procedure does not have is refused, naming the
-- columns it has.
SELECT pdb_cypher('CREATE (h:DegHub {name: "hub"}) WITH h UNWIND range(1, 3) AS i CREATE (h)-[:DEG_SPOKE]->(:DegSpoke {i: i})');
SELECT pdb_cypher('CALL pdb.degree_centrality("both", 3) YIELD node_id, degree_score RETURN degree_score ORDER BY degree_score DESC');
SELECT pdb_cypher('CALL pdb.degree_centrality("both", 3) YIELD node_id, centrality RETURN centrality ORDER BY centrality DESC');
SELECT pdb_cypher('MATCH (n) WHERE n:DegHub OR n:DegSpoke DETACH DELETE n');

-- SHOW INDEXES answers one row per index: the label lookup is always there.
SELECT count(*) > 0 AS found
FROM pdb_cypher('SHOW INDEXES') AS r
WHERE r->>'name' = 'pdb_nodes_labels' AND r->>'state' = 'ONLINE';

-- ==============================================================================
-- A key is listed under exactly the name it is stored under
-- ==============================================================================
-- Every key a user writes, `_`-prefixed or not, is listed by keys(),
-- values(), properties() and {.*}, for nodes, relationships and maps; the
-- engine's own keys (pdb_is_engine_key) are neither listed nor writable.
SELECT 'Engine keys: user _-keys are listed' AS test;
SELECT * FROM pdb_cypher('CREATE (n:V399 {c: 1}) SET n._x = 5, n.__x = 6, n._idx = 7, n._ID = 8, n._id_ = 9
  RETURN keys(n) AS ks, size(values(n)) AS nv, properties(n) AS p, n {.*} AS m');
SELECT * FROM pdb_cypher('CREATE (:V399 {c: 2})-[r:V399R {_w: 1, c: 2}]->(:V399 {c: 3})
  RETURN keys(r) AS ks, properties(r) AS p');
SELECT * FROM pdb_cypher('WITH {_a: 1, b: 2} AS m
  RETURN keys(m) AS ks, values(m) AS vs, properties(m) AS p, m {.*} AS proj');
-- A map naming an engine key lists without it, as an entity does.
SELECT * FROM pdb_cypher('RETURN keys({_a: 1, _id: 2, _rev: 3}) AS ks');

-- A user write of an engine key raises, through every write path; the
-- statement's error text is the answer.
SELECT 'Engine keys: refused on every write' AS test;
CREATE FUNCTION pg_temp.v399_err(stmt text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pdb_cypher(stmt);
    RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
    RETURN regexp_replace(SQLERRM, '\s+', ' ', 'g');
END;
$$;
SELECT w, pg_temp.v399_err(q) AS answer FROM (VALUES
  ('SET n._rev', 'MATCH (n:V399 {c: 1}) SET n._rev = 1'),
  ('SET n[$k] _uuid', 'MATCH (n:V399 {c: 1}) WITH n, ''_uuid'' AS k SET n[k] = 1'),
  ('SET n += {_ttl_expires}', 'MATCH (n:V399 {c: 1}) SET n += {_ttl_expires: 1}'),
  ('SET n = {_meta_x}', 'MATCH (n:V399 {c: 1}) SET n = {c: 1, _meta_x: 1}'),
  ('SET n._id', 'MATCH (n:V399 {c: 1}) SET n._id = 1'),
  ('CREATE {_stub}', 'CREATE (:V399 {_stub: 1})'),
  ('CREATE rel {_path}', 'MATCH (a:V399 {c: 1}) CREATE (a)-[:V399R {_path: 1}]->(a)'),
  ('MERGE {_neo4j_id}', 'MERGE (n:V399 {_neo4j_id: 1})'),
  ('MERGE ON MATCH SET _updated_at', 'MERGE (n:V399 {c: 1}) ON MATCH SET n._updated_at = 1'),
  ('REMOVE n._neo4j_labels', 'MATCH (n:V399 {c: 1}) REMOVE n._neo4j_labels'),
  ('a user _-key writes', 'MATCH (n:V399 {c: 1}) SET n._y = 1, n += {__z: 2}')
) AS t(w, q);
SELECT * FROM pdb_cypher('MATCH (n:V399 {c: 1}) RETURN keys(n) AS ks');

-- keys() and values() take a map, a node or a relationship: a path is a
-- type error, never the keys of its wrapper.
SELECT 'Engine keys: a path is no map' AS test;
SELECT pg_temp.v399_err('MATCH p = (:V399 {c: 2})-[:V399R]->() RETURN keys(p)') AS keys_of_path,
       pg_temp.v399_err('MATCH p = (:V399 {c: 2})-[:V399R]->() RETURN values(p)') AS values_of_path;

-- apoc.map.values given a node names its user properties only.
SELECT * FROM pdb_cypher('MATCH (n:V399 {c: 1})
  RETURN apoc.map.values(n, ["_x", "_id", "_labels", "c"]) AS vs');

-- The engine's own keys in SQL: the predicate, and an entity read through it.
SELECT 'Engine keys: the set' AS test;
SELECT k, pdb_engine_key(k) AS engine
  FROM unnest(ARRAY['_id', '_labels', '_type', '_start', '_end', '_stub', '_path',
                    '_neo4j_id', '_neo4j_labels', '_rev', '_updated_at', '_uuid',
                    '_ttl_expires', '_meta_age', '_meta_', '_x', '__x', '_idx', '_meta',
                    'meta_x', '', 'id']) AS k;
SELECT pdb_entity_user_props('{"_id": 1, "_labels": ["A"], "_x": 1, "_rev": 2, "c": 3}') AS node,
       pdb_entity_user_props('{"_id": 1, "_type": "T", "_start": 1, "_end": 2, "_uuid": "u", "w": 1}') AS rel,
       pdb_entity_user_props('{"_id": 1, "_rev": 2}') AS plain_map;

-- The APOC writers refuse an engine key as the Cypher writes do.
SELECT w, pg_temp.v399_err(q) AS answer FROM (VALUES
  ('apoc.create.setProperty _rev', 'MATCH (n:V399 {c: 1}) CALL apoc.create.setProperty(n, ''_rev'', 1) YIELD node RETURN 1'),
  ('apoc.create.node {_uuid}', 'CALL apoc.create.node([''V399''], {_uuid: ''u''}) YIELD node RETURN 1'),
  ('apoc.merge.node {_meta_k}', 'CALL apoc.merge.node([''V399''], {_meta_k: 1}) YIELD node RETURN 1')
) AS t(w, q);

-- The APOC map functions given a node or a relationship list its user
-- properties; given a map, every key.
SELECT 'Engine keys: the APOC map functions' AS test;
SELECT * FROM pdb_cypher('MATCH (n:V399 {c: 1})
  RETURN apoc.map.keys(n) AS ks, size(apoc.map.sortedProperties(n)) AS nsp,
         apoc.any.properties(n) AS ap, apoc.convert.toMap(n) AS tm,
         apoc.map.keys({_a: 1, _id: 2}) AS map_ks');

-- The SQL listers: the export lists a user _-key and hides an engine key
-- the SQL modules stored; the fingerprint moves with a user _-key only.
SELECT 'Engine keys: the SQL listers' AS test;
CREATE TEMP TABLE v399_fp AS
  SELECT node_id, pdb_node_fingerprint(node_id) AS fp
    FROM pdb_nodes WHERE node_type = 'V399' AND properties->>'c' = '1';
UPDATE pdb_nodes SET properties = properties || '{"_rev": 4, "_meta_c": "m"}'
 WHERE node_id = (SELECT node_id FROM v399_fp);
SELECT bool_or(strpos(s, '_x: 5') > 0) AS user_key_exported,
       bool_or(strpos(s, '_rev') > 0 OR strpos(s, '_meta_c') > 0) AS engine_key_exported
  FROM pdb_export_cypher('{"label": "V399"}') AS s;
SELECT pdb_node_fingerprint(node_id) = fp AS engine_key_leaves_fingerprint
  FROM v399_fp;
UPDATE pdb_nodes SET properties = properties || '{"_q": 1}'
 WHERE node_id = (SELECT node_id FROM v399_fp);
SELECT pdb_node_fingerprint(node_id) <> fp AS user_key_moves_fingerprint
  FROM v399_fp;

-- scoped cleanup for the engine-key cases
SELECT * FROM pdb_cypher('MATCH (n:V399) DETACH DELETE n RETURN count(*) AS deleted');

-- A doubled backtick inside a backtick name is one backtick, for a
-- property, a label and a map key.
SELECT 'Doubled backtick reads as one' AS test;
SELECT * FROM pdb_cypher('CREATE (n:`V399``L` {c: 10, `x``y`: 1}) SET n.`a``b` = 2
  RETURN keys(n) AS ks, n.`a``b` AS ab, labels(n) AS ls');
SELECT * FROM pdb_cypher('MATCH (n:`V399``L`) DETACH DELETE n RETURN count(*) AS deleted');

-- No property holds NaN or an infinity (the values themselves are tested
-- above): the properties are JSONB, whose text (the form
-- pg_dump writes) has no NaN or infinity, so a stored one could not be
-- restored.  Every write refuses it by the property's name.
SELECT pdb_cypher('CREATE (n:InfProp {x: 1.0 / 0}) RETURN n');
SELECT pdb_cypher('CREATE (n:InfProp {x: [1.0, 0.0 / 0.0]}) RETURN n');
SELECT pdb_cypher('CREATE (n:InfProp {y: 1}) SET n.x = -1.0 / 0 RETURN n');
SELECT pdb_cypher('CREATE (n:InfProp {y: 2}) SET n += {x: 0.0 / 0.0} RETURN n');
SELECT pdb_cypher('CREATE (n:InfProp {y: 3}) SET n = {x: 1.0 / 0} RETURN n');
SELECT pdb_cypher('MERGE (n:InfProp {x: 1.0 / 0}) RETURN n');
SELECT pdb_cypher('CREATE (a:InfProp)-[r:INF_REL {w: 1.0 / 0}]->(b:InfProp) RETURN r');
SELECT pdb_cypher('CREATE (a:InfProp {y: 4})-[r:INF_REL]->(b:InfProp {y: 5}) SET r.w = 0.0 / 0.0 RETURN r');
SELECT pdb_cypher('MATCH (n:InfProp) RETURN count(n) AS stored');

-- A float is a float at every magnitude.  A Cypher float is held as a
-- numeric with a fraction digit, so a float of 1e15 or more is written out
-- in positional digits with ".0" (an exponent keeps no fraction digit in a
-- numeric).  Every row of the table below is checked under the float
-- printer's verify mode, which compares its text with the reparse loop's.
SET plexaridb.jsonb_direct_verify = on;
-- Literals 1e0 to 1e308, their negatives and 1.25 times each (not whole
-- below 1e2): every one is FLOAT; the count proves every row ran.
SELECT count(*) AS literals, count(*) FILTER (WHERE t <> 'FLOAT NOT NULL') AS not_float
FROM generate_series(0, 308) AS e,
     LATERAL (VALUES ('1e' || e), ('-1e' || e), ('1.25e' || e), ('-1.25e' || e)) AS l(lit),
     LATERAL pdb_cypher(format('RETURN valueType(%s) AS t', lit)) AS r,
     LATERAL (SELECT r->>'t') AS v(t);
-- The same values stored as properties and read back.
SELECT pdb_cypher($$UNWIND range(0, 308) AS e
  CREATE (:Mag592 {e: e, a: 10.0 ^ e, b: -(10.0 ^ e), c: 1.25 * 10.0 ^ e, d: -1.25 * 10.0 ^ e})$$)
  ->>'nodes_created' AS stored;
SELECT * FROM pdb_cypher($$MATCH (n:Mag592)
  RETURN count(n) AS nodes,
         count(CASE WHEN valueType(n.a) <> 'FLOAT NOT NULL' OR valueType(n.b) <> 'FLOAT NOT NULL'
                      OR valueType(n.c) <> 'FLOAT NOT NULL' OR valueType(n.d) <> 'FLOAT NOT NULL'
                    THEN 1 END) AS not_float$$);
RESET plexaridb.jsonb_direct_verify;
-- An integer of the same magnitude stays an integer; the float equals it
-- and the float written out in digits.
SELECT * FROM pdb_cypher($$RETURN valueType(1000000000000000000) AS int_type,
  valueType(1e18) AS float_type, 1e18 = 1000000000000000000 AS equal_int,
  1e20 = 100000000000000000000.0 AS equal_digits, 1e20 AS written$$);
-- A stored large float reads back as the same float, set by CREATE and by
-- SET, with the literal-to-parameter rewrite on and off.
SELECT * FROM pdb_cypher($$CREATE (n:Big592 {x: 1e20}) SET n.y = 2.0e17
  RETURN valueType(n.x) AS x, valueType(n.y) AS y$$);
SELECT * FROM pdb_cypher($$MATCH (n:Big592) SET n.z = 3.0e19, n.w = 2.0
  RETURN valueType(n.z) AS z, valueType(n.w) AS w, n.x = 1e20 AS x_kept$$);
SET plexaridb.cypher_lit_normalize = off;
SELECT * FROM pdb_cypher($$MATCH (n:Big592) SET n.v = 4.0e19
  RETURN valueType(n.v) AS v$$);
RESET plexaridb.cypher_lit_normalize;
-- toString writes a float as Neo4j does (Java's Double.toString):
-- positional from 1e-3 to below 1e7, otherwise an E exponent; string
-- concatenation writes it the same way.  An integer keeps its digits.
SELECT * FROM pdb_cypher($$RETURN toString(1e20) AS a, toString(1.5e-7) AS b,
  toString(1.0) AS c, toString(123456.7) AS d, toString(1e7) AS e, toString(9999999.0) AS f,
  toString(0.001) AS g, toString(0.0001) AS h, toString(-2.5e10) AS i,
  toString(100000000000000000) AS j, 'x' + 1e20 AS k, toStringOrNull(1e300) AS l,
  toString(0.0) AS m, toString(0.1 + 0.2) AS n$$);
SELECT pdb_cypher('MATCH (n:Mag592) DETACH DELETE n') IS NOT NULL AS mag_cleanup;
-- An unaliased float literal names its column as written, as Neo4j names
-- it.  Statements that differ only in how a float is written share a
-- cached plan (the pattern's literal is rewritten to a parameter, and the
-- key holds a float by value), and each still names its own column, in
-- either order in one session.
SELECT * FROM pdb_cypher('RETURN 1e20, 1e-7, 1.0, -0.5, .5, 1E3, 2.50');
SELECT pdb_cypher_cache_clear();
SELECT * FROM pdb_cypher($$MATCH (n:Big592 {x: 1e20}) RETURN 100000000000000000000.0$$);
SELECT * FROM pdb_cypher($$MATCH (n:Big592 {x: 1e20}) RETURN 1e20$$);
SELECT * FROM pdb_cypher($$MATCH (n:Big592 {x: 1e20}) RETURN 100000000000000000000.0$$);
SELECT (pdb_cypher_cache_stats()->>'hits')::int AS shared_plan_hits;
SELECT * FROM pdb_cypher('RETURN 1.0 + 2.5, [1e20, 2.0]');
