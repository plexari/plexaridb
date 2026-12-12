-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Filters on relationship properties: inline property maps on a
-- relationship, WHERE predicates on relationship properties (equality,
-- IN lists, OR, comparisons, STARTS WITH), predicates combining node and
-- relationship properties, and variable-length patterns.  Each must
-- return exactly the matching relationships.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup: create test graph with edge properties
SELECT pdb_cypher('CREATE (a:Idx263 {name: "Alice", dept: "Engineering", salary: 95000})');
SELECT pdb_cypher('CREATE (b:Idx263 {name: "Bob", dept: "Sales", salary: 75000})');
SELECT pdb_cypher('CREATE (c:Idx263 {name: "Charlie", dept: "Engineering", salary: 88000})');
SELECT pdb_cypher('CREATE (d:Idx263 {name: "Diana", dept: "Marketing", salary: 82000})');
SELECT pdb_cypher('CREATE (e:Idx263 {name: "Eve", dept: "Engineering", salary: 110000})');

-- Edges with rich properties
SELECT pdb_cypher('MATCH (a:Idx263 {name: "Alice"}), (b:Idx263 {name: "Bob"}) CREATE (a)-[:COLLAB {project: "Alpha", hours: 20, priority: "high"}]->(b)');
SELECT pdb_cypher('MATCH (a:Idx263 {name: "Alice"}), (c:Idx263 {name: "Charlie"}) CREATE (a)-[:COLLAB {project: "Beta", hours: 10, priority: "low"}]->(c)');
SELECT pdb_cypher('MATCH (b:Idx263 {name: "Bob"}), (d:Idx263 {name: "Diana"}) CREATE (b)-[:COLLAB {project: "Alpha", hours: 15, priority: "high"}]->(d)');
SELECT pdb_cypher('MATCH (c:Idx263 {name: "Charlie"}), (e:Idx263 {name: "Eve"}) CREATE (c)-[:COLLAB {project: "Gamma", hours: 30, priority: "medium"}]->(e)');
SELECT pdb_cypher('MATCH (d:Idx263 {name: "Diana"}), (a:Idx263 {name: "Alice"}) CREATE (d)-[:COLLAB {project: "Delta", hours: 5, priority: "low"}]->(a)');
SELECT pdb_cypher('MATCH (e:Idx263 {name: "Eve"}), (a:Idx263 {name: "Alice"}) CREATE (e)-[:MANAGES {since: "2023-01-01", level: "senior"}]->(a)');
SELECT pdb_cypher('MATCH (e:Idx263 {name: "Eve"}), (c:Idx263 {name: "Charlie"}) CREATE (e)-[:MANAGES {since: "2023-06-15", level: "junior"}]->(c)');

-- ====================================================================
-- Test 1: Inline edge property filter (string equality)
-- The inline {priority: "high"} on the relationship filters it
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'b' AS to_name
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB {priority: "high"}]->(b:Idx263)
    RETURN a.name AS a, b.name AS b
') AS result
ORDER BY result->>'a';

-- ====================================================================
-- Test 2: Inline edge property filter (numeric equality)
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'hours' AS hours
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB {hours: 20}]->(b:Idx263)
    RETURN a.name AS a, r.hours AS hours
') AS result;

-- ====================================================================
-- Test 3: Inline edge property filter on a different edge type
-- ====================================================================
SELECT result->>'a' AS manager, result->>'level' AS level
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:MANAGES {level: "senior"}]->(b:Idx263)
    RETURN a.name AS a, r.level AS level
') AS result;

-- ====================================================================
-- Test 4: Combined node + edge inline properties
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'b' AS to_name
FROM pdb_cypher('
    MATCH (a:Idx263 {name: "Alice"})-[r:COLLAB {priority: "high"}]->(b:Idx263)
    RETURN a.name AS a, b.name AS b
') AS result;

-- ====================================================================
-- Test 5: Inline edge property with no match returns empty
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB {priority: "critical"}]->(b:Idx263)
    RETURN a.name AS a
') AS result;

-- ====================================================================
-- Test 6: Inline edge property combined with explicit WHERE
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'b' AS to_name
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB {priority: "high"}]->(b:Idx263)
    WHERE r.hours > 10
    RETURN a.name AS a, b.name AS b
') AS result
ORDER BY result->>'a';

-- ====================================================================
-- Test 7: Explicit WHERE with edge property equality
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'b' AS to_name
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB]->(b:Idx263)
    WHERE r.priority = "high"
    RETURN a.name AS a, b.name AS b
') AS result
ORDER BY result->>'a';

-- ====================================================================
-- Test 8: WHERE with IN-list on edge property
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'project' AS project
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB]->(b:Idx263)
    WHERE r.project IN ["Alpha", "Gamma"]
    RETURN a.name AS a, r.project AS project
') AS result
ORDER BY result->>'project', result->>'a';

-- ====================================================================
-- Test 9: WHERE with OR on edge properties
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'project' AS project
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB]->(b:Idx263)
    WHERE r.priority = "high" OR r.priority = "medium"
    RETURN a.name AS a, r.project AS project
') AS result
ORDER BY result->>'project';

-- ====================================================================
-- Test 10: WHERE with numeric comparison on edge property
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'hours' AS hours
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB]->(b:Idx263)
    WHERE r.hours >= 15
    RETURN a.name AS a, r.hours AS hours
') AS result
ORDER BY (result->>'hours')::int;

-- ====================================================================
-- Test 11: VarExpand with inline edge property filter
-- ====================================================================
SELECT result->>'a' AS start_name, result->>'b' AS end_name
FROM pdb_cypher('
    MATCH (a:Idx263 {name: "Alice"})-[r:COLLAB*1..3 {priority: "high"}]->(b:Idx263)
    RETURN a.name AS a, b.name AS b
') AS result
ORDER BY result->>'b';

-- ====================================================================
-- Test 12: VarExpand with WHERE on edge property
-- ====================================================================
SELECT result->>'a' AS start_name, result->>'b' AS end_name
FROM pdb_cypher('
    MATCH (a:Idx263 {name: "Alice"})-[r:COLLAB*1..2]->(b:Idx263)
    WHERE r.hours >= 10
    RETURN a.name AS a, b.name AS b
') AS result
ORDER BY result->>'b';

-- ====================================================================
-- Test 13: Inline edge props with nonexistent property returns no match
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH ()-[r:COLLAB {archived: true}]->()
    RETURN r
') AS result;

-- ====================================================================
-- Test 14: Edge property STARTS WITH pushdown
-- ====================================================================
SELECT result->>'project' AS project
FROM pdb_cypher('
    MATCH ()-[r:COLLAB]->(b:Idx263)
    WHERE r.project STARTS WITH "Al"
    RETURN r.project AS project
') AS result
ORDER BY result->>'project';

-- ====================================================================
-- Test 15: Node property with edge property combined WHERE
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'b' AS to_name
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB]->(b:Idx263)
    WHERE a.dept = "Engineering" AND r.priority = "high"
    RETURN a.name AS a, b.name AS b
') AS result
ORDER BY result->>'a';

-- ====================================================================
-- Test 16: Inline edge property same result as explicit WHERE
-- Both should return exactly Alice->Bob and Bob->Diana
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'b' AS to_name
FROM pdb_cypher('
    MATCH (a:Idx263)-[r:COLLAB {priority: "high"}]->(b:Idx263)
    RETURN a.name AS a, b.name AS b
') AS result
ORDER BY result->>'a';

-- ====================================================================
-- Cleanup
-- ====================================================================
SELECT pdb_cypher('MATCH (n:Idx263) DETACH DELETE n');
