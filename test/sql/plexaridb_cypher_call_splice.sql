-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load the extension.
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- PlexariDB Cypher CALL {} Subquery Splice Correctness Test
-- ==============================================================================
-- CALL {} subqueries return the right number of rows in every case below:
-- each outer row is joined with each row its subquery returns.  ArangoDB
-- issue 14297 describes an engine that returned fewer rows.
-- ==============================================================================

SET client_min_messages TO warning;

-- Start from empty graph tables.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- The test graph:
--   A -[:R]-> B -[:R]-> C
--   A -[:R]-> C
--   D and E carry label Y and have no edges; they serve the cartesian
--   product tests.
SELECT pdb_create_node(1, 'X', '{"name": "A"}'::jsonb);
SELECT pdb_create_node(2, 'X', '{"name": "B"}'::jsonb);
SELECT pdb_create_node(3, 'X', '{"name": "C"}'::jsonb);
SELECT pdb_create_node(4, 'Y', '{"name": "D"}'::jsonb);
SELECT pdb_create_node(5, 'Y', '{"name": "E"}'::jsonb);
SELECT pdb_create_edge(1, 2, 'R', '{}'::jsonb);
SELECT pdb_create_edge(1, 3, 'R', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'R', '{}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Test 1: a correlated CALL returns one row per outer row and inner match
-- ==============================================================================
SELECT 'Test 1: correlated CALL row multiplication' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X)
    CALL { WITH n MATCH (n)-[:R]->(m) RETURN m.name AS friend }
    RETURN n.name AS person, friend
    ORDER BY person, friend
');

-- ==============================================================================
-- Test 2: Uncorrelated CALL — cartesian product (3 X × 2 Y = 6 rows)
-- ==============================================================================
SELECT 'Test 2: uncorrelated CALL cartesian product' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X)
    CALL { MATCH (y:Y) RETURN y.name AS yname }
    RETURN n.name AS xname, yname
    ORDER BY xname, yname
');

-- ==============================================================================
-- Test 3: LIMIT inside inner CALL (per-outer-row limiting)
-- ==============================================================================
SELECT 'Test 3: LIMIT inside inner CALL' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X)
    CALL { WITH n MATCH (n)-[:R]->(m) RETURN m.name AS friend ORDER BY friend LIMIT 1 }
    RETURN n.name AS person, friend
    ORDER BY person, friend
');

-- ==============================================================================
-- Test 4: UNION ALL inside CALL {}
-- ==============================================================================
SELECT 'Test 4: UNION ALL inside CALL' AS test;
SELECT * FROM pdb_cypher('
    CALL {
        MATCH (n:X) WHERE n.name = "A"
        RETURN n.name AS name
        UNION ALL
        MATCH (n:Y)
        RETURN n.name AS name
    }
    RETURN name
    ORDER BY name
');

-- ==============================================================================
-- Test 5: OPTIONAL MATCH inside CALL (NULL propagation for no-match)
-- ==============================================================================
SELECT 'Test 5: OPTIONAL MATCH inside CALL' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X)
    CALL { With n OPTIONAL MATCH (n)-[:R]->(m) RETURN m.name AS friend }
    RETURN n.name AS person, friend
    ORDER BY person, friend
');

-- ==============================================================================
-- Test 6: Multiple sequential CALL {} subqueries
-- ==============================================================================
SELECT 'Test 6: sequential CALL subqueries' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X {name: "A"})
    CALL { With n MATCH (n)-[:R]->(m) RETURN m.name AS friend }
    CALL { With friend RETURN friend + "!" AS decorated }
    RETURN n.name AS person, friend, decorated
    ORDER BY friend
');

-- ==============================================================================
-- Test 7: Nested CALL {} (CALL inside CALL)
-- ==============================================================================
SELECT 'Test 7: nested CALL subqueries' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X {name: "A"})
    CALL {
        WITH n
        MATCH (n)-[:R]->(m)
        CALL {
            WITH m
            MATCH (m)-[:R]->(p)
            RETURN p.name AS end_node
        }
        RETURN m.name AS mid, end_node
    }
    RETURN n.name AS start, mid, end_node
');

-- ==============================================================================
-- Test 8: CALL with WHERE filtering inner results
-- ==============================================================================
SELECT 'Test 8: CALL with WHERE filter' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X)
    CALL { With n MATCH (n)-[:R]->(m) WHERE m.name <> "C" RETURN m.name AS friend }
    RETURN n.name AS person, friend
    ORDER BY person, friend
');

-- ==============================================================================
-- Test 9: WITH + aggregation after CALL (groups correctly)
-- ==============================================================================
SELECT 'Test 9: aggregation after CALL' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X)
    CALL { With n MATCH (n)-[:R]->(m) RETURN m.name AS friend }
    WITH n.name AS person, collect(friend) AS friends
    RETURN person, friends
    ORDER BY person
');

-- ==============================================================================
-- Test 10: Correlated CALL with outer var in inner WHERE
-- ==============================================================================
SELECT 'Test 10: correlated CALL with outer var in WHERE' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X)
    WITH n, n.name AS nname
    CALL { With nname MATCH (m:X) WHERE m.name > nname RETURN m.name AS other }
    RETURN nname, other
    ORDER BY nname, other
');

-- ==============================================================================
-- Test 11: SKIP inside inner CALL
-- ==============================================================================
SELECT 'Test 11: SKIP inside inner CALL' AS test;
SELECT * FROM pdb_cypher('
    MATCH (n:X {name: "A"})
    CALL { With n MATCH (n)-[:R]->(m) RETURN m.name AS friend ORDER BY friend SKIP 1 }
    RETURN n.name AS person, friend
');

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
