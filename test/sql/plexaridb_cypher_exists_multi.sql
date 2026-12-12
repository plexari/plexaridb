-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- EXISTS/COUNT Subqueries with Multiple MATCH Clauses
-- ==============================================================================
-- Tests EXISTS and COUNT subqueries whose body holds one or more MATCH
-- clauses, with and without WHERE, correlated to the outer MATCH.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Create test graph: social + work network
SELECT pdb_create_node(200, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(201, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(202, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(203, 'Person', '{"name": "Diana", "age": 28}'::jsonb);
SELECT pdb_create_node(204, 'Company', '{"name": "TechCorp"}'::jsonb);
SELECT pdb_create_node(205, 'Company', '{"name": "DataCo"}'::jsonb);
SELECT pdb_create_node(206, 'City', '{"name": "NYC"}'::jsonb);
SELECT pdb_create_node(207, 'City', '{"name": "London"}'::jsonb);

-- KNOWS relationships
SELECT pdb_create_edge(200, 201, 'KNOWS', '{}'::jsonb);     -- Alice->Bob
SELECT pdb_create_edge(200, 202, 'KNOWS', '{}'::jsonb);     -- Alice->Charlie
SELECT pdb_create_edge(201, 202, 'KNOWS', '{}'::jsonb);     -- Bob->Charlie
SELECT pdb_create_edge(201, 203, 'KNOWS', '{}'::jsonb);     -- Bob->Diana
SELECT pdb_create_edge(203, 200, 'KNOWS', '{}'::jsonb);     -- Diana->Alice

-- WORKS_AT relationships
SELECT pdb_create_edge(200, 204, 'WORKS_AT', '{}'::jsonb);  -- Alice->TechCorp
SELECT pdb_create_edge(201, 205, 'WORKS_AT', '{}'::jsonb);  -- Bob->DataCo
SELECT pdb_create_edge(202, 204, 'WORKS_AT', '{}'::jsonb);  -- Charlie->TechCorp

-- LOCATED_IN relationships
SELECT pdb_create_edge(204, 206, 'LOCATED_IN', '{}'::jsonb); -- TechCorp->NYC
SELECT pdb_create_edge(205, 207, 'LOCATED_IN', '{}'::jsonb); -- DataCo->London

RESET client_min_messages;

-- ==============================================================================
-- Test 1: EXISTS over a bare pattern (no MATCH keyword)
-- ==============================================================================
SELECT 'Test 1: Single-pattern EXISTS (bare)' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { (p)-[:KNOWS]->(:Person) }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 2: Single-MATCH EXISTS (with MATCH keyword)
-- ==============================================================================
SELECT 'Test 2: Single-MATCH EXISTS' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { MATCH (p)-[:KNOWS]->(:Person) }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 3: EXISTS with a WHERE clause, which filters the subquery's rows
-- ==============================================================================
SELECT 'Test 3: EXISTS with WHERE clause' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { MATCH (p)-[:KNOWS]->(f:Person) WHERE f.name = ''Bob'' }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 4: Multi-MATCH EXISTS (two MATCH clauses)
-- ==============================================================================
SELECT 'Test 4: Multi-MATCH EXISTS' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { MATCH (p)-[:KNOWS]->(f) MATCH (f)-[:WORKS_AT]->(:Company) }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 5: Multi-MATCH EXISTS with WHERE
-- ==============================================================================
SELECT 'Test 5: Multi-MATCH EXISTS with WHERE' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS {
        MATCH (p)-[:KNOWS]->(f)
        MATCH (f)-[:WORKS_AT]->(c:Company)
        WHERE c.name = ''TechCorp''
    }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 6: Three MATCH clauses in EXISTS
-- ==============================================================================
SELECT 'Test 6: Three MATCH EXISTS' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS {
        MATCH (p)-[:KNOWS]->(f)
        MATCH (f)-[:WORKS_AT]->(c:Company)
        MATCH (c)-[:LOCATED_IN]->(city:City)
    }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 7: Three MATCH with WHERE on final clause
-- ==============================================================================
SELECT 'Test 7: Three MATCH EXISTS with WHERE' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS {
        MATCH (p)-[:KNOWS]->(f)
        MATCH (f)-[:WORKS_AT]->(c:Company)
        MATCH (c)-[:LOCATED_IN]->(city:City)
        WHERE city.name = ''NYC''
    }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 8: COUNT with a single MATCH
-- ==============================================================================
SELECT 'Test 8: COUNT single MATCH' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, COUNT { MATCH (p)-[:KNOWS]->() } AS friends
    ORDER BY name
');

-- ==============================================================================
-- Test 9: COUNT with multi-MATCH
-- ==============================================================================
SELECT 'Test 9: COUNT multi-MATCH' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name,
           COUNT { MATCH (p)-[:KNOWS]->(f) MATCH (f)-[:WORKS_AT]->(:Company) } AS knows_workers
    ORDER BY name
');

-- ==============================================================================
-- Test 10: COUNT with multi-MATCH and WHERE
-- ==============================================================================
SELECT 'Test 10: COUNT multi-MATCH with WHERE' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name,
           COUNT {
               MATCH (p)-[:KNOWS]->(f)
               MATCH (f)-[:WORKS_AT]->(c:Company)
               WHERE c.name = ''TechCorp''
           } AS techcorp_friends
    ORDER BY name
');

-- ==============================================================================
-- Test 11: NOT EXISTS with multi-MATCH
-- ==============================================================================
SELECT 'Test 11: NOT EXISTS multi-MATCH' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE NOT EXISTS { MATCH (p)-[:KNOWS]->(f) MATCH (f)-[:WORKS_AT]->(:Company) }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 12: EXISTS over a bare pattern followed by WHERE
-- ==============================================================================
SELECT 'Test 12: Bare pattern EXISTS with WHERE' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { (p)-[:KNOWS]->(f:Person) WHERE f.name = ''Charlie'' }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- Test 13: COUNT over a bare pattern
-- ==============================================================================
SELECT 'Test 13: COUNT bare pattern' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, COUNT { (p)-[:KNOWS]->() } AS friends
    ORDER BY name
');

-- ==============================================================================
-- Test 14: WHERE with AND in EXISTS
-- ==============================================================================
SELECT 'Test 14: EXISTS WHERE with AND' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS {
        MATCH (p)-[:KNOWS]->(f:Person)
        WHERE f.name = ''Bob'' AND f.age = 25
    }
    RETURN p.name AS name ORDER BY name
');
-- Bob's age is the number 25: the string '25' equals nothing, as in MATCH.
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS {
        MATCH (p)-[:KNOWS]->(f:Person)
        WHERE f.name = ''Bob'' AND f.age = ''25''
    }
    RETURN p.name AS name ORDER BY name
');

-- ====================================================================
-- NOT EXISTS over a single relationship pattern
-- The SQL the executor writes turns NOT EXISTS { (var)-[:TYPE]->(:Label) }
-- into an anti-join rather than a subquery run per row.
-- ====================================================================

-- Setup: Alice -[:NE660K]-> Bob -[:NE660K]-> Carol, Diana alone, and
-- Alice -[:NE660_LIVES]-> NYC.
SELECT pdb_cypher('CREATE (a:NE660 {name: "Alice"})');
SELECT pdb_cypher('CREATE (b:NE660 {name: "Bob"})');
SELECT pdb_cypher('CREATE (c:NE660 {name: "Carol"})');
SELECT pdb_cypher('CREATE (d:NE660 {name: "Diana"})');
SELECT pdb_cypher('CREATE (n:NE660City {name: "NYC"})');
SELECT pdb_cypher('MATCH (a:NE660 {name: "Alice"}), (b:NE660 {name: "Bob"}) CREATE (a)-[:NE660K]->(b)');
SELECT pdb_cypher('MATCH (b:NE660 {name: "Bob"}), (c:NE660 {name: "Carol"}) CREATE (b)-[:NE660K]->(c)');
SELECT pdb_cypher('MATCH (a:NE660 {name: "Alice"}), (n:NE660City {name: "NYC"}) CREATE (a)-[:NE660_LIVES]->(n)');

-- NOT EXISTS: nodes with no outgoing NE660K relationship (Carol, Diana)
SELECT * FROM pdb_cypher('
    MATCH (n:NE660) WHERE NOT EXISTS { (n)-[:NE660K]->() }
    RETURN n.name ORDER BY n.name
');

-- NOT EXISTS: nodes with no outgoing NE660_LIVES relationship (Bob, Carol,
-- Diana)
SELECT * FROM pdb_cypher('
    MATCH (n:NE660) WHERE NOT EXISTS { (n)-[:NE660_LIVES]->() }
    RETURN n.name ORDER BY n.name
');

-- NOT EXISTS: nodes with no outgoing relationship at all (Carol, Diana)
SELECT * FROM pdb_cypher('
    MATCH (n:NE660) WHERE NOT EXISTS { (n)-->() }
    RETURN n.name ORDER BY n.name
');

-- NOT EXISTS with destination label
SELECT * FROM pdb_cypher('
    MATCH (n:NE660) WHERE NOT EXISTS { (n)-[:NE660_LIVES]->(:NE660City) }
    RETURN n.name ORDER BY n.name
');

-- NOT EXISTS on the node an Expand reaches
SELECT * FROM pdb_cypher('
    MATCH (a:NE660)-[:NE660K]->(b:NE660) WHERE NOT EXISTS { (b)-[:NE660K]->() }
    RETURN a.name, b.name ORDER BY a.name
');

-- NOT EXISTS combined with scalar filter
SELECT * FROM pdb_cypher('
    MATCH (n:NE660) WHERE n.name > "C" AND NOT EXISTS { (n)-[:NE660K]->() }
    RETURN n.name ORDER BY n.name
');

-- NOT EXISTS over an incoming pattern (no incoming NE660K)
SELECT * FROM pdb_cypher('
    MATCH (n:NE660) WHERE NOT EXISTS { (n)<-[:NE660K]-() }
    RETURN n.name ORDER BY n.name
');

-- EXISTS over the same pattern returns the other nodes
SELECT * FROM pdb_cypher('
    MATCH (n:NE660) WHERE EXISTS { (n)-[:NE660K]->() }
    RETURN n.name ORDER BY n.name
');

-- Cleanup
SELECT pdb_cypher('MATCH (n:NE660) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:NE660City) DETACH DELETE n');

-- ==============================================================================
-- COUNT and EXISTS subqueries over an undirected pattern (a)--()
-- The SQL written for the subquery matches both directions, so
-- COUNT { (a)--() } counts incoming relationships too.
-- ==============================================================================
SELECT pdb_cypher('CREATE (a:UD {n:"a"})-[:E]->(b:UD {n:"b"})-[:E]->(c:UD {n:"c"})-[:E]->(a), (a)-[:E]->(d:UD {n:"d"})');

-- a has 2 outgoing (b,d) + 1 incoming (c) = 3 undirected.
SELECT pdb_cypher('MATCH (a:UD) RETURN a.n AS name, COUNT { (a)--() } AS deg, COUNT { (a)-->() } AS out_deg, COUNT { (a)<--() } AS in_deg ORDER BY name');

-- EXISTS sees a node whose only relationship is incoming.
SELECT pdb_cypher('MATCH (n:UD) WHERE EXISTS { (n)--() } RETURN n.n AS name ORDER BY name');

SELECT pdb_cypher('MATCH (n:UD) DETACH DELETE n');

-- ==============================================================================
-- Cleanup
-- ==============================================================================

SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
