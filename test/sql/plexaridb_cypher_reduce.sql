-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_cypher_reduce.sql - Tests for REDUCE expression
--
-- Tests the reduce(accumulator = init, variable IN list | expression) syntax

-- Setup
--
-- Unique label and id block (V931*, 931xxx) rather than a bare `Person`
-- with ids 1/2/3: when a schedule runs every test in one database, a
-- generic label would match other tests' rows and a MATCH here would pick
-- up whichever Alice it found first.  The sequences are not reset for the
-- same reason: a reset would make other tests' ids collide with this
-- one's.
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- Create test data
SELECT pdb_create_node(931001, 'V931Person', '{"name": "Alice", "scores": [10, 20, 30]}'::jsonb);
SELECT pdb_create_node(931002, 'V931Person', '{"name": "Bob", "scores": [5, 15, 25, 35]}'::jsonb);
SELECT pdb_create_node(931003, 'V931Person', '{"name": "Charlie", "scores": []}'::jsonb);
SELECT pdb_create_edge(931001, 931002, 'V931KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(931002, 931003, 'V931KNOWS', '{}'::jsonb);

-- Test 1: Basic reduce - sum of list elements
SELECT * FROM pdb_cypher(
    'RETURN reduce(total = 0, x IN [1, 2, 3, 4, 5] | total + x) AS sum',
    NULL);

-- Test 2: Reduce with string concatenation
SELECT * FROM pdb_cypher(
    'WITH ["Hello", " ", "World"] AS words
     RETURN reduce(s = "", w IN words | s + w) AS greeting',
    NULL);

-- Test 3: Reduce on node property (array)
SELECT * FROM pdb_cypher(
    'MATCH (p:V931Person) WHERE p.name = "Alice"
     RETURN p.name, reduce(total = 0, s IN p.scores | total + s) AS total_score',
    NULL);

-- Test 4: Reduce with multiplication (factorial-like)
SELECT * FROM pdb_cypher(
    'RETURN reduce(product = 1, x IN [1, 2, 3, 4, 5] | product * x) AS factorial',
    NULL);

-- Test 5: Reduce on empty list returns initial value
SELECT * FROM pdb_cypher(
    'MATCH (p:V931Person) WHERE p.name = "Charlie"
     RETURN p.name, reduce(total = 42, s IN p.scores | total + s) AS total_score',
    NULL);

-- Test 6: Reduce with nested expression
SELECT * FROM pdb_cypher(
    'RETURN reduce(acc = 0, x IN [1, 2, 3] | acc + x * x) AS sum_of_squares',
    NULL);

-- Cleanup
SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type = 'V931KNOWS';
DELETE FROM pdb_nodes WHERE node_labels @> ARRAY['V931Person']::text[];
RESET client_min_messages;
