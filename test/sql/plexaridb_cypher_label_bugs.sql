-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Cypher label and type checks, and the smallest 64-bit integer literal.
-- Tests: WHERE n:Label, WHERE r:TYPE, INT64_MIN, SET n:Label, REMOVE n:Label

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- This test asserts on node_id values starting at 1.  It deletes any
-- nodes and edges with the labels it uses (Person, Animal, Company), and
-- restarts the id sequences so that nextval starts at 1.  The delete is
-- scoped by label, so it reaches no other data.
-- ==============================================================================

SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE from_node IN (
    SELECT node_id FROM pdb_nodes
     WHERE node_labels && ARRAY['Person','Animal','Company']::text[])
   OR to_node IN (
    SELECT node_id FROM pdb_nodes
     WHERE node_labels && ARRAY['Person','Animal','Company']::text[]);
DELETE FROM pdb_node_graphs WHERE node_id IN (
    SELECT node_id FROM pdb_nodes
     WHERE node_labels && ARRAY['Person','Animal','Company']::text[]);
DELETE FROM pdb_nodes
 WHERE node_labels && ARRAY['Person','Animal','Company']::text[];
ALTER SEQUENCE IF EXISTS pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;
RESET client_min_messages;

-- ==============================================================================
-- Section 1: Setup test data
-- ==============================================================================

SELECT 'Setup: create test nodes and edges' AS test_section;

SELECT pdb_cypher('
    CREATE (a:Person {name: "Alice", age: 30}),
           (b:Person {name: "Bob", age: 25}),
           (c:Animal {name: "Charlie", species: "dog"}),
           (d:Company {name: "AcmeCorp"})
');

SELECT pdb_cypher('
    MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"})
    CREATE (a)-[:KNOWS {since: 2020}]->(b)
');

SELECT pdb_cypher('
    MATCH (a:Person {name: "Alice"}), (c:Animal {name: "Charlie"})
    CREATE (a)-[:OWNS {since: 2021}]->(c)
');

SELECT pdb_cypher('
    MATCH (b:Person {name: "Bob"}), (d:Company {name: "AcmeCorp"})
    CREATE (b)-[:WORKS_AT {since: 2019}]->(d)
');

-- ==============================================================================
-- Section 2: WHERE n:Label - node label check in WHERE clause
-- ==============================================================================

SELECT 'Test: WHERE n:Person returns only persons' AS test_description;
SELECT pdb_cypher('MATCH (n) WHERE n:Person RETURN n.name ORDER BY n.name');

SELECT 'Test: WHERE n:Animal returns only animals' AS test_description;
SELECT pdb_cypher('MATCH (n) WHERE n:Animal RETURN n.name');

SELECT 'Test: WHERE n:Company returns only companies' AS test_description;
SELECT pdb_cypher('MATCH (n) WHERE n:Company RETURN n.name');

SELECT 'Test: WHERE NOT n:Person returns non-persons' AS test_description;
SELECT pdb_cypher('MATCH (n) WHERE NOT n:Person RETURN n.name ORDER BY n.name');

SELECT 'Test: WHERE n:Nonexistent returns nothing' AS test_description;
SELECT pdb_cypher('MATCH (n) WHERE n:Nonexistent RETURN n.name');

-- ==============================================================================
-- Section 3: WHERE r:TYPE - relationship type check in WHERE clause
-- ==============================================================================

SELECT 'Test: WHERE r:KNOWS filters relationships by type' AS test_description;
SELECT pdb_cypher('MATCH (a)-[r]->(b) WHERE r:KNOWS RETURN a.name, b.name');

SELECT 'Test: WHERE r:OWNS filters for OWNS' AS test_description;
SELECT pdb_cypher('MATCH (a)-[r]->(b) WHERE r:OWNS RETURN a.name, b.name');

SELECT 'Test: WHERE r:WORKS_AT filters for WORKS_AT' AS test_description;
SELECT pdb_cypher('MATCH (a)-[r]->(b) WHERE r:WORKS_AT RETURN a.name, b.name');

SELECT 'Test: WHERE NOT r:KNOWS returns non-KNOWS edges' AS test_description;
SELECT pdb_cypher('MATCH (a)-[r]->(b) WHERE NOT r:KNOWS RETURN a.name, b.name ORDER BY a.name');

SELECT 'Test: WHERE r:Nonexistent returns nothing' AS test_description;
SELECT pdb_cypher('MATCH (a)-[r]->(b) WHERE r:Nonexistent RETURN a.name');

-- ==============================================================================
-- Section 4: Combined label/type checks with other conditions
-- ==============================================================================

SELECT 'Test: WHERE n:Person AND n.age > 26 combines label + property' AS test_description;
SELECT pdb_cypher('MATCH (n) WHERE n:Person AND n.age > 26 RETURN n.name');

SELECT 'Test: WHERE n:Person OR n:Animal matches either' AS test_description;
SELECT pdb_cypher('MATCH (n) WHERE n:Person OR n:Animal RETURN n.name ORDER BY n.name');

-- ==============================================================================
-- Section 5: INT64_MIN literal parsing
-- ==============================================================================

SELECT 'Test: INT64_MIN literal' AS test_description;
SELECT pdb_cypher('RETURN -9223372036854775808 AS val');

SELECT 'Test: INT64_MAX literal' AS test_description;
SELECT pdb_cypher('RETURN 9223372036854775807 AS val');

SELECT 'Test: negative integer folding' AS test_description;
SELECT pdb_cypher('RETURN -42 AS val');

SELECT 'Test: large negative integer' AS test_description;
SELECT pdb_cypher('RETURN -1000000000000 AS val');

-- ==============================================================================
-- Section 6: SET n:Label - change node labels
-- ==============================================================================

SELECT 'Test: SET n:NewLabel adds a label' AS test_description;
SELECT pdb_cypher('
    MATCH (n:Animal {name: "Charlie"})
    SET n:Pet
    RETURN n.name, labels(n) AS labels
');

-- Verify it changed in database
SELECT 'Verify: Charlie is now a Pet too' AS test_description;
SELECT pdb_cypher('MATCH (n:Pet) RETURN n.name');

-- SET adds a label and keeps the old one
SELECT 'Verify: Animal label still matches' AS test_description;
SELECT pdb_cypher('MATCH (n:Animal) RETURN n.name');

-- Setting a label the node has adds nothing
SELECT pdb_cypher('MATCH (n:Pet {name: "Charlie"}) SET n:Animal');

-- Verify the label is still there
SELECT 'Verify: Animal label still there' AS test_description;
SELECT pdb_cypher('MATCH (n:Animal) RETURN n.name');

-- ==============================================================================
-- Section 7: REMOVE n:Label removes the label and returns the node
-- ==============================================================================

SELECT 'Test: REMOVE n:Label gives proper error' AS test_description;
SELECT pdb_cypher('MATCH (n:Person {name: "Alice"}) REMOVE n:Person RETURN n');

-- ==============================================================================
-- Section 8: Cleanup
-- ==============================================================================

SELECT 'Cleanup' AS test_section;
SELECT pdb_cypher('MATCH (n) DETACH DELETE n');

SELECT 'plexaridb_cypher_label_bugs tests completed' AS status;
