-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Relationship property predicates in several query shapes.
-- The planner may push an edge property predicate into the SQL it writes,
-- also when the predicate comes after a WITH or inside a CALL {} subquery,
-- and may render a single-property equality as a GIN @> containment.  The
-- test checks the rows each shape returns, not the plan.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}');
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}');
SELECT pdb_create_node(3, 'Person', '{"name": "Carol", "age": 35}');
SELECT pdb_create_node(4, 'Company', '{"name": "Acme"}');
SELECT pdb_create_node(5, 'Company', '{"name": "Globex"}');
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020, "strength": "strong"}');
SELECT pdb_create_edge(2, 3, 'KNOWS', '{"since": 2021, "strength": "weak"}');
SELECT pdb_create_edge(1, 3, 'KNOWS', '{"since": 2019, "strength": "strong"}');
SELECT pdb_create_edge(1, 4, 'WORKS_AT', '{"role": "engineer", "since": 2018}');
SELECT pdb_create_edge(2, 5, 'WORKS_AT', '{"role": "manager", "since": 2020}');
SELECT pdb_create_edge(3, 4, 'WORKS_AT', '{"role": "designer", "since": 2022}');

-- ==============================================================================
-- 1. Basic: edge property predicate on direct MATCH (baseline)
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)-[r:KNOWS]->(b:Person)
    WHERE r.since > 2019
    RETURN a.name AS src, b.name AS dst, r.since AS year
    ORDER BY year
');

-- ==============================================================================
-- 2. Edge predicate through WITH scope
-- The predicate on r.since can be pushed back into the Expand's edge filter.
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)-[r:KNOWS]->(b:Person)
    WITH a, r, b
    WHERE r.since >= 2020
    RETURN a.name AS src, b.name AS dst, r.since AS year
    ORDER BY year
');

-- ==============================================================================
-- 3. Edge predicate with aliased edge through WITH
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)-[r:KNOWS]->(b:Person)
    WITH a.name AS src_name, r, b.name AS dst_name
    WHERE r.since = 2021
    RETURN src_name, dst_name, r.since AS year
');

-- ==============================================================================
-- 4. Two edge predicates in one WHERE (a range and an equality)
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)-[r:KNOWS]->(b:Person)
    WHERE r.since >= 2019 AND r.strength = ''strong''
    RETURN a.name AS src, b.name AS dst, r.since AS year
    ORDER BY year
');

-- ==============================================================================
-- 5. Edge predicate in second MATCH after WITH
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)
    WITH a
    MATCH (a)-[r:WORKS_AT]->(c:Company)
    WHERE r.role = ''engineer''
    RETURN a.name AS person, c.name AS company, r.role AS role
');

-- ==============================================================================
-- 6. Multi-hop with edge predicate through WITH
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)-[r1:KNOWS]->(b:Person)-[r2:WORKS_AT]->(c:Company)
    WITH a, r1, b, c
    WHERE r1.since >= 2020
    RETURN a.name AS src, b.name AS mid, c.name AS company
    ORDER BY src
');

-- ==============================================================================
-- 7. A single edge property equality, the shape a GIN @> containment can serve
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)-[r:KNOWS]->(b:Person)
    WHERE r.strength = ''strong''
    RETURN a.name AS src, b.name AS dst
    ORDER BY src
');

-- ==============================================================================
-- 8. CALL {} subquery with edge predicate
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)
    WHERE a.name = ''Alice''
    CALL {
        WITH a
        MATCH (a)-[r:KNOWS]->(b:Person)
        WHERE r.since >= 2020
        RETURN b.name AS friend
    }
    RETURN a.name AS person, friend
    ORDER BY friend
');

-- ==============================================================================
-- 9. Nested WITH with edge property carried through
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)-[r:KNOWS]->(b:Person)
    WITH a, r, b
    WITH a.name AS src, r.since AS year, b.name AS dst
    WHERE year >= 2020
    RETURN src, dst, year
    ORDER BY year
');

-- ==============================================================================
-- 10. VarExpand with a predicate on the start node
-- ==============================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Person)-[r:KNOWS*1..2]->(b:Person)
    WHERE a.name = ''Alice''
    RETURN a.name AS src, b.name AS dst
    ORDER BY dst
');

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
