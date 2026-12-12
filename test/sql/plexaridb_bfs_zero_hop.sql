-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: BFS zero-hop start node inclusion
-- Verifies *0..N semantics that include the start node in results.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup: A -> B -> C
SELECT pdb_cypher('MATCH (n:BfsZH) DETACH DELETE n');
SELECT pdb_cypher('CREATE (:BfsZH:Person {name: "A"})');
SELECT pdb_cypher('CREATE (:BfsZH:Employee {name: "B"})');
SELECT pdb_cypher('CREATE (:BfsZH:Person {name: "C"})');
SELECT pdb_cypher('MATCH (a:BfsZH {name: "A"}), (b:BfsZH {name: "B"}) CREATE (a)-[:KNOWS]->(b)');
SELECT pdb_cypher('MATCH (b:BfsZH {name: "B"}), (c:BfsZH {name: "C"}) CREATE (b)-[:KNOWS]->(c)');

-- Section 1: *0..2 includes start node
SELECT pdb_cypher('MATCH (a:BfsZH {name: "A"})-[:KNOWS*0..2]->(b) RETURN b.name ORDER BY b.name');

-- Section 2: *1..2 excludes the start node
SELECT pdb_cypher('MATCH (a:BfsZH {name: "A"})-[:KNOWS*1..2]->(b) RETURN b.name ORDER BY b.name');

-- Section 3: *0..0 returns only start
SELECT pdb_cypher('MATCH (a:BfsZH {name: "A"})-[:KNOWS*0..0]->(b) RETURN b.name');

-- Section 4: *0..1 returns start + 1-hop
SELECT pdb_cypher('MATCH (a:BfsZH {name: "A"})-[:KNOWS*0..1]->(b) RETURN b.name ORDER BY b.name');

-- Section 5: Destination label filter with *0..
SELECT pdb_cypher('MATCH (a:BfsZH {name: "A"})-[:KNOWS*0..2]->(b:Person) RETURN b.name ORDER BY b.name');

-- Section 6: Path variable with *0..
SELECT pdb_cypher('MATCH p = (a:BfsZH {name: "A"})-[:KNOWS*0..1]->(b) RETURN b.name, length(p) AS len ORDER BY b.name');

-- Cleanup
SELECT pdb_cypher('MATCH (n:BfsZH) DETACH DELETE n');
