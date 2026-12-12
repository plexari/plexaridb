-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher Pattern Comprehension Tests
-- Tests [(node)-[:REL]->(target) WHERE pred | expr] syntax
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Setup: Create test graph
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'Person', '{"name": "Diana", "age": 28}'::jsonb);
SELECT pdb_create_node(10, 'Company', '{"name": "Acme"}'::jsonb);

SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{"since": 2019}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(1, 10, 'WORKS_AT', '{"role": "engineer"}'::jsonb);
SELECT pdb_create_edge(2, 10, 'WORKS_AT', '{"role": "manager"}'::jsonb);

-- ==============================================================================
-- Test: Basic pattern comprehension - collect friend names
-- ==============================================================================
SELECT 'Test: basic pattern comp' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' RETURN [(n)-[:KNOWS]->(m) | m.name] AS friends'
);

-- ==============================================================================
-- Test: Pattern comprehension - with WHERE filter
-- ==============================================================================
SELECT 'Test: pattern comp with WHERE' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' RETURN [(n)-[:KNOWS]->(m) WHERE m.age > 30 | m.name] AS older_friends'
);

-- ==============================================================================
-- Test: Pattern comprehension - collect ages
-- ==============================================================================
SELECT 'Test: pattern comp collect ages' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' RETURN [(n)-[:KNOWS]->(m) | m.age] AS friend_ages'
);

-- ==============================================================================
-- Test: Pattern comprehension - different relationship type
-- ==============================================================================
SELECT 'Test: pattern comp WORKS_AT' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' RETURN [(n)-[:WORKS_AT]->(c) | c.name] AS companies'
);

-- ==============================================================================
-- Test: Pattern comprehension - no matches returns empty list
-- ==============================================================================
SELECT 'Test: pattern comp empty' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Diana'' RETURN [(n)-[:KNOWS]->(m) | m.name] AS friends'
);

-- ==============================================================================
-- Test: Pattern comprehension - incoming direction
-- ==============================================================================
SELECT 'Test: pattern comp incoming' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Charlie'' RETURN [(n)<-[:KNOWS]-(m) | m.name] AS known_by'
);

-- ==============================================================================
-- Test: Pattern comprehension - with label filter on target
-- ==============================================================================
SELECT 'Test: pattern comp label filter' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' RETURN [(n)-[:KNOWS]->(m:Person) | m.name] AS person_friends'
);

-- ==============================================================================
-- Test: Pattern comprehension - per-row for multiple nodes
-- ==============================================================================
SELECT 'Test: pattern comp per-row' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) RETURN n.name AS person, [(n)-[:KNOWS]->(m) | m.name] AS friends ORDER BY person'
);

-- ==============================================================================
-- Test: Pattern comprehension - expression in map
-- ==============================================================================
SELECT 'Test: pattern comp expression' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' RETURN [(n)-[:KNOWS]->(m) | m.age * 2] AS doubled_ages'
);

-- ==============================================================================
-- A pattern comprehension whose pattern names no outer variable enumerates
-- the whole pattern
-- ==============================================================================
-- [(x:L)-[:R]->(y:L) | y.id] introduces every node it names: openCypher
-- evaluates it as the full pattern match, once per outer row.  A start
-- node bound by no outer variable joins a node scan filtered by its labels
-- and inline properties, rather than anchoring only on a bound end and
-- answering an empty list, and its variable is bound per row for the WHERE
-- and the map.  Graph: 1->2, 1->3, 2->3.
SELECT pdb_cypher('CREATE (a:V183P {id: 1})-[:V183K]->(b:V183P {id: 2}), (a)-[:V183K]->(c:V183P {id: 3}), (b)-[:V183K]->(c)') IS NOT NULL AS v183_fixture;
-- Every match, in a RETURN and inside size(): [2, 3, 3] and 3.
SELECT pdb_cypher('RETURN [(x:V183P)-[:V183K]->(y:V183P) | y.id] AS ys, size([(x:V183P)-[:V183K]->(y:V183P) | 1]) AS n');
-- The WHERE and the map see the start: 2 matches from x.id = 1, sums 3 and 4.
SELECT pdb_cypher('RETURN size([(x:V183P)-[:V183K]->(y:V183P) WHERE x.id = 1 | y.id]) AS n, [(x:V183P)-[:V183K]->(y:V183P) WHERE x.id = 1 | x.id + y.id] AS sums');
-- Inline properties on the free start, two hops, the incoming direction,
-- an undirected hop (each edge both ways): [3], [3], [2, 3, 3], six ids.
SELECT pdb_cypher('RETURN [(x:V183P {id: 2})-[:V183K]->(y:V183P) | y.id] AS from2, [(x:V183P)-[:V183K]->(:V183P)-[:V183K]->(z:V183P) | z.id] AS two_hop, [(x:V183P)<-[:V183K]-(y:V183P) | x.id] AS incoming, size([(x:V183P)-[:V183K]-(y:V183P) | 1]) AS undirected');
-- The anchored form beside it, the control: [2, 3].
SELECT pdb_cypher('MATCH (a:V183P {id: 1}) RETURN [(a)-[:V183K]->(y:V183P) | y.id] AS anchored');
-- Evaluated once per outer row: the same list on each of two rows.
SELECT pdb_cypher('UNWIND [1, 2] AS k RETURN k, size([(x:V183P)-[:V183K]->(y:V183P) | 1]) AS n');
SELECT pdb_cypher('MATCH (n:V183P) DETACH DELETE n') IS NOT NULL AS v183_cleanup;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_patterncomp tests completed' as status;
