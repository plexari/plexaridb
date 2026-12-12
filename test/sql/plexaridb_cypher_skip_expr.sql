-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- SKIP and LIMIT take a constant expression.  A literal works; a variable,
-- a pattern or a COUNT {} subquery, from the same WITH or an earlier one,
-- is refused with NonConstantExpression, as Neo4j refuses it.
-- ==============================================================================

-- Setup
SELECT pdb_cypher('MATCH (n) DETACH DELETE n');
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_cypher('CREATE (a:SkipPerson {name: "Alice"})');
SELECT pdb_cypher('CREATE (b:SkipPerson {name: "Bob"})');
SELECT pdb_cypher('CREATE (c:SkipPerson {name: "Charlie"})');
SELECT pdb_cypher('CREATE (d:SkipPerson {name: "Diana"})');
SELECT pdb_cypher('CREATE (e:SkipPerson {name: "Eve"})');

-- ==============================================================================
-- Section 1: SKIP with a literal
-- ==============================================================================

SELECT pdb_cypher('MATCH (n:SkipPerson) RETURN n.name ORDER BY n.name SKIP 2');
SELECT pdb_cypher('MATCH (n:SkipPerson) RETURN n.name ORDER BY n.name SKIP 0');
SELECT pdb_cypher('MATCH (n:SkipPerson) RETURN n.name ORDER BY n.name SKIP 5');

-- ==============================================================================
-- Section 2: LIMIT with a literal
-- ==============================================================================

SELECT pdb_cypher('MATCH (n:SkipPerson) RETURN n.name ORDER BY n.name LIMIT 3');
SELECT pdb_cypher('MATCH (n:SkipPerson) RETURN n.name ORDER BY n.name LIMIT 0');

-- ==============================================================================
-- Section 3: SKIP reading a variable of the same WITH clause is refused
-- ==============================================================================

-- The variable holds a literal.
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH 2 AS c, n ORDER BY n.name SKIP c RETURN n.name');

-- The variable holds an expression.
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH 1 + 1 AS c, n ORDER BY n.name SKIP c RETURN n.name');

-- ==============================================================================
-- Section 4: LIMIT reading a variable of the same WITH clause is refused
-- ==============================================================================

-- The variable holds a literal.
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH 3 AS lim, n ORDER BY n.name LIMIT lim RETURN n.name');

-- ==============================================================================
-- Section 5: SKIP reading a COUNT {} subquery's result is refused
-- ==============================================================================

-- The count of every SkipPerson node.
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH COUNT { MATCH (m:SkipPerson) } AS c, n SKIP c RETURN n.name ORDER BY n.name');

-- The count of the nodes a filter keeps.
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH COUNT { MATCH (m:SkipPerson) WHERE m.name STARTS WITH "A" } AS c, n ORDER BY n.name SKIP c RETURN n.name');

-- ==============================================================================
-- Section 6: LIMIT reading a COUNT {} subquery's result is refused
-- ==============================================================================

-- The count of the nodes whose name starts with "A".
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH COUNT { MATCH (m:SkipPerson) WHERE m.name STARTS WITH "A" } AS c, n ORDER BY n.name LIMIT c RETURN n.name');

-- The count of the nodes whose name sorts before "D".
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH COUNT { MATCH (m:SkipPerson) WHERE m.name < "D" } AS c, n ORDER BY n.name LIMIT c RETURN n.name');

-- ==============================================================================
-- Section 7: SKIP or LIMIT reading a variable of an earlier WITH is refused
-- ==============================================================================

-- Variable from preceding WITH used in RETURN SKIP
SELECT pdb_cypher('WITH 2 AS c MATCH (n:SkipPerson) RETURN n.name ORDER BY n.name SKIP c');

-- Variable from preceding WITH used in RETURN LIMIT
SELECT pdb_cypher('WITH 2 AS lim MATCH (n:SkipPerson) RETURN n.name ORDER BY n.name LIMIT lim');

-- ==============================================================================
-- Section 8: SKIP and LIMIT both reading variables are refused
-- ==============================================================================

-- Both from same WITH clause
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH 1 AS s, 2 AS l, n ORDER BY n.name SKIP s LIMIT l RETURN n.name');

-- ==============================================================================
-- Section 9: variables holding 0 or more than the row count are refused too
-- ==============================================================================

-- SKIP of a variable holding 0.
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH 0 AS c, n ORDER BY n.name SKIP c RETURN n.name');

-- LIMIT of a variable larger than the row count.
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH 100 AS lim, n ORDER BY n.name LIMIT lim RETURN n.name');

-- SKIP of a variable larger than the row count.
SELECT pdb_cypher('MATCH (n:SkipPerson) WITH 100 AS c, n ORDER BY n.name SKIP c RETURN n.name');

-- ==============================================================================
-- A count is a constant, an integer of zero or more, as Neo4j 5.26 holds it
-- ==============================================================================

-- A variable is refused even where its value is the same on every row: k is 2
-- here, and the executor could otherwise read another row's slot for it.
SELECT pdb_cypher('WITH 2 AS k UNWIND [1, 2, 3] AS x WITH x, k RETURN x LIMIT k');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x WITH x LIMIT x RETURN x');
SELECT pdb_cypher('WITH 2 AS k UNWIND [1, 2, 3] AS x RETURN x SKIP [k][0]');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x SKIP COUNT { UNWIND [1] AS y RETURN y }');
-- A variable that a list comprehension binds is local to it, so the
-- comprehension is a constant.
SELECT count(*) AS comprehension FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT size([y IN [1, 2] | y])');
SELECT count(*) AS arithmetic FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT 1 + 1');
SELECT count(*) AS by_function FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT toInteger($l)', '{"l": "1"}');

-- A parameter is checked by its value, even when there are no input rows:
-- an integer of zero or more is taken, anything else is refused.
SELECT count(*) AS parameter FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT $l', '{"l": 2}');
SELECT count(*) AS parameter FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x SKIP $l', '{"l": 2}');
SELECT count(*) AS past_an_int FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT $l', '{"l": 3000000000}');
SELECT count(*) AS past_an_int FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x SKIP $l', '{"l": 3000000000}');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT $l', '{"l": "2"}');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x SKIP $l', '{"l": "2"}');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT $l', '{"l": 1.5}');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT $l', '{"l": 5.0}');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT $l', '{"l": -1}');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT $l', '{"l": null}');
SELECT pdb_cypher('UNWIND [] AS x RETURN x LIMIT $l', '{"l": "a"}');
SELECT pdb_cypher('UNWIND [] AS x RETURN x SKIP $l', '{"l": -1}');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT ''a''');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT true');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT null');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT [1]');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT 0 - 1');
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT toString(1)');
-- The same statement again with a good value runs: no cached plan keeps
-- the refusal.
SELECT count(*) AS parameter_again FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x LIMIT $l', '{"l": 1}');

-- Cleanup
SELECT pdb_cypher('MATCH (n:SkipPerson) DELETE n');
