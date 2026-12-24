-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test toBooleanOrNull, toFloatOrNull, toIntegerOrNull functions
-- openCypher OrNull conversion function compatibility

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- toIntegerOrNull: valid integer
SELECT pdb_cypher('RETURN toIntegerOrNull(42) AS v');

-- toIntegerOrNull: string to integer
SELECT pdb_cypher('RETURN toIntegerOrNull("123") AS v');

-- toIntegerOrNull: float truncation
SELECT pdb_cypher('RETURN toIntegerOrNull(3.14) AS v');

-- toIntegerOrNull: null input
SELECT pdb_cypher('RETURN toIntegerOrNull(null) AS v');

-- toIntegerOrNull: invalid string returns null
SELECT pdb_cypher('RETURN toIntegerOrNull("abc") AS v');

-- toFloatOrNull: valid float
SELECT pdb_cypher('RETURN toFloatOrNull(3.14) AS v');

-- toFloatOrNull: integer to float
SELECT pdb_cypher('RETURN toFloatOrNull(42) AS v');

-- toFloatOrNull: null input
SELECT pdb_cypher('RETURN toFloatOrNull(null) AS v');

-- toFloatOrNull: invalid string returns null
SELECT pdb_cypher('RETURN toFloatOrNull("abc") AS v');

-- toFloatOrNull: a boolean is null, as toFloat refuses it (Neo4j 5.26)
SELECT pdb_cypher('RETURN toFloatOrNull(true) AS a, toFloatOrNull(false) AS b');

-- toBooleanOrNull: true string
SELECT pdb_cypher('RETURN toBooleanOrNull("true") AS v');

-- toBooleanOrNull: false string
SELECT pdb_cypher('RETURN toBooleanOrNull("false") AS v');

-- toBooleanOrNull: the strings "1" and "0" are not booleans; Neo4j 5
-- returns null for both, and so does toBoolean.
SELECT pdb_cypher('RETURN toBooleanOrNull("1") AS v');
SELECT pdb_cypher('RETURN toBooleanOrNull("0") AS a, toBoolean("1") AS b, toBoolean("0") AS c');

-- toBooleanOrNull and toBoolean: a string is trimmed and read in any case.
SELECT pdb_cypher('RETURN toBooleanOrNull(" true ") AS a, toBoolean("TRUE") AS b, toBoolean(" fAlSe") AS c, toBooleanOrNull("") AS d');

-- toBooleanOrNull and toBoolean: an integer is false at zero, true otherwise.
SELECT pdb_cypher('RETURN toBooleanOrNull(1) AS a, toBooleanOrNull(0) AS b, toBoolean(-5) AS c, toBoolean(0) AS d');

-- toBooleanOrNull: a float, a list or a map is null, not an error ...
SELECT pdb_cypher('RETURN toBooleanOrNull(1.5) AS a, toBooleanOrNull([true]) AS b, toBooleanOrNull({k: true}) AS c');

-- ... while toBoolean refuses a float.
SELECT pdb_cypher('RETURN toBoolean(1.0) AS v');

-- toBooleanList converts each element as toBooleanOrNull does.
SELECT pdb_cypher('RETURN toBooleanList(["1", 0, 2, " true ", 1.5, "x", null, true]) AS v');

-- The list conversions: an element that is a list or a map is one element,
-- which gives null, so the result has the list's length.  toStringList gives
-- a temporal value its text.  The answers are Neo4j 5.26's.
SELECT pdb_cypher('RETURN toIntegerList([[1, 2], 3, {a: 1}, true, 1.7, "4", "x", null, point({x: 1, y: 2})]) AS v');
SELECT pdb_cypher('RETURN toFloatList([true, 1, "2.5", "x", [1], {a: 1}, null, date("2020-01-01")]) AS v');
SELECT pdb_cypher('RETURN toBooleanList([[true], {a: 1}, 1.5, 1, 0, "true", "x", null, date("2020-01-01")]) AS v');
SELECT pdb_cypher('RETURN toStringList([date("2020-01-01"), "a", 1, 1.5, true, null, [1], {a: 1}, duration("P1D"), datetime("2020-01-01T00:00:00Z")]) AS v');
SELECT pdb_cypher('RETURN toIntegerList([]) AS a, toIntegerList(null) AS b, toStringList([[[]]]) AS c');

-- toStringOrNull gives what toString gives, and null where toString refuses.
SELECT pdb_cypher('RETURN toStringOrNull(date("2020-01-01")) AS a, toStringOrNull(duration("P1D")) AS b, toStringOrNull(localtime("10:00")) AS c, toStringOrNull(1.5) AS d, toStringOrNull([1]) AS e, toStringOrNull({a: 1}) AS f');
SELECT pdb_cypher('WITH point({x: 1, y: 2}) AS p RETURN toStringOrNull(p) = toString(p) AS same');
-- A map is taken for a point only where its coordinates are numbers.
SELECT pdb_cypher('RETURN toStringOrNull({x: "left", y: "top"}) AS a, toStringOrNull({x: 1}) AS b, toStringOrNull({x: 1, y: null}) AS c, toStringOrNull({longitude: 1, latitude: "a"}) AS d, toStringOrNull({x: 1, y: 2, z: "a"}) AS e, toStringList([{x: "left", y: "top"}, 1]) AS f');
SELECT pdb_cypher('RETURN toString({x: "left", y: "top"}) AS v');
SELECT pdb_cypher('RETURN toStringOrNull({x: 1, y: 2, srid: 1e20}) AS v');

-- toBooleanOrNull: null input
SELECT pdb_cypher('RETURN toBooleanOrNull(null) AS v');

-- toBooleanOrNull: invalid string returns null
SELECT pdb_cypher('RETURN toBooleanOrNull("abc") AS v');

-- The conversion functions without OrNull still work
SELECT pdb_cypher('RETURN toInteger(42) AS v');
SELECT pdb_cypher('RETURN toFloat(3.14) AS v');
SELECT pdb_cypher('RETURN toBoolean("true") AS v');
