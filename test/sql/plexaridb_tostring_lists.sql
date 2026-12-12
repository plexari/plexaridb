-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- toString() with lists and maps
-- Also tests stdev/stdevp aggregates

-- Setup
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- toString with integer list
SELECT pdb_cypher('RETURN toString([1, 2, 3]) AS result');

-- toString with empty list
SELECT pdb_cypher('RETURN toString([]) AS result');

-- toString with string list
SELECT pdb_cypher('RETURN toString(["hello", "world"]) AS result');

-- toString with boolean list
SELECT pdb_cypher('RETURN toString([true, false, true]) AS result');

-- toString with nested lists
SELECT pdb_cypher('RETURN toString([[1, 2], [3, 4]]) AS result');

-- toString with mixed-type list
SELECT pdb_cypher('RETURN toString([1, "two", true, null]) AS result');

-- toString with map (object)
SELECT pdb_cypher('RETURN toString({name: "Alice", age: 30}) AS result');

-- toString still works with scalars
SELECT pdb_cypher('RETURN toString(42) AS result');
SELECT pdb_cypher('RETURN toString(3.14) AS result');
SELECT pdb_cypher('RETURN toString(true) AS result');
SELECT pdb_cypher('RETURN toString(null) AS result');

-- toString with collected list
SELECT pdb_cypher('UNWIND [1,2,3,4,5] AS x WITH collect(x) AS lst RETURN toString(lst) AS result');

-- stdev (sample standard deviation, N-1 denominator)
SELECT pdb_cypher('UNWIND [1,2,3,4,5] AS x RETURN stdev(x) AS result');

-- stdevp (population standard deviation, N denominator)
SELECT pdb_cypher('UNWIND [1,2,3,4,5] AS x RETURN stdevp(x) AS result');

-- stdev with single element (returns 0)
SELECT pdb_cypher('UNWIND [10] AS x RETURN stdev(x) AS result');

-- stdevp with single element (returns 0)
SELECT pdb_cypher('UNWIND [10] AS x RETURN stdevp(x) AS result');

-- stdev with empty set (returns 0)
SELECT pdb_cypher('UNWIND range(1,0) AS x RETURN stdev(x) AS result');

-- stdev and stdevp together
SELECT pdb_cypher('UNWIND [2, 4, 4, 4, 5, 5, 7, 9] AS x RETURN stdev(x) AS sd, stdevp(x) AS sdp');

-- stdev with identical values (should be 0)
SELECT pdb_cypher('UNWIND [5, 5, 5, 5] AS x RETURN stdev(x) AS sd, stdevp(x) AS sdp');
