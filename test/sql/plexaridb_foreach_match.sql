-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_foreach_match.sql
-- Tests: a FOREACH body may contain a MATCH clause, for bulk graph
-- operations

-- Setup
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- ==============================================================================
-- Section 1: Setup test data
-- ==============================================================================
SELECT pdb_cypher('CREATE (:FMPerson {name: "Alice", dept: "Eng"}),
                          (:FMPerson {name: "Bob", dept: "Eng"}),
                          (:FMPerson {name: "Charlie", dept: "Sales"}),
                          (:FMPerson {name: "Diana", dept: "Sales"})
                   RETURN "ok" AS status');

SELECT pdb_cypher('CREATE (:FMTeam {name: "Alpha"}),
                          (:FMTeam {name: "Beta"})
                   RETURN "ok" AS status');

-- ==============================================================================
-- Section 2: FOREACH + MATCH with inline property filter + SET
-- ==============================================================================
SELECT pdb_cypher('FOREACH (name IN ["Alice", "Bob"] |
                     MATCH (n:FMPerson {name: name})
                     SET n.verified = true
                   ) RETURN "done" AS status');

-- Verify: Alice and Bob verified, Charlie and Diana not
SELECT pdb_cypher('MATCH (n:FMPerson) RETURN n.name, n.verified ORDER BY n.name');

-- ==============================================================================
-- Section 3: FOREACH + MATCH with WHERE clause + SET
-- ==============================================================================
SELECT pdb_cypher('FOREACH (dept IN ["Eng", "Sales"] |
                     MATCH (n:FMPerson) WHERE n.dept = dept
                     SET n.tagged = dept
                   ) RETURN "done" AS status');

-- Verify: all persons have tagged property
SELECT pdb_cypher('MATCH (n:FMPerson) RETURN n.name, n.tagged ORDER BY n.name');

-- ==============================================================================
-- Section 4: FOREACH + MATCH + CREATE (bulk linking)
-- ==============================================================================
SELECT pdb_cypher('FOREACH (name IN ["Alice", "Bob"] |
                     MATCH (p:FMPerson {name: name}), (t:FMTeam {name: "Alpha"})
                     CREATE (p)-[:FM_MEMBER]->(t)
                   ) RETURN "done" AS status');

-- Verify: Alice and Bob linked to Alpha
SELECT pdb_cypher('MATCH (p:FMPerson)-[:FM_MEMBER]->(t:FMTeam) RETURN p.name, t.name ORDER BY p.name');

-- ==============================================================================
-- Section 5: FOREACH + MATCH with no results (silent pass-through)
-- ==============================================================================
SELECT pdb_cypher('FOREACH (name IN ["NonExistent", "Nobody"] |
                     MATCH (n:FMPerson {name: name})
                     SET n.found = true
                   ) RETURN "done" AS status');

-- Verify: no nodes have found = true
SELECT pdb_cypher('MATCH (n:FMPerson) WHERE n.found = true RETURN count(n) AS cnt');

-- ==============================================================================
-- Section 6: FOREACH + MATCH + DETACH DELETE
-- ==============================================================================
-- Create some temporary nodes
SELECT pdb_cypher('FOREACH (v IN [100, 200, 300] |
                     CREATE (:FMTemp {val: v})
                   ) RETURN "done" AS status');

SELECT pdb_cypher('MATCH (n:FMTemp) RETURN count(n) AS cnt');

-- Delete specific ones
SELECT pdb_cypher('FOREACH (v IN [100, 300] |
                     MATCH (n:FMTemp) WHERE n.val = v
                     DETACH DELETE n
                   ) RETURN "done" AS status');

-- Only val=200 should remain
SELECT pdb_cypher('MATCH (n:FMTemp) RETURN n.val ORDER BY n.val');

-- ==============================================================================
-- Section 7: FOREACH + MATCH + MERGE (find-or-create pattern)
-- ==============================================================================
SELECT pdb_cypher('FOREACH (name IN ["Alice", "Bob", "Eve"] |
                     MATCH (p:FMPerson {name: name})
                     MERGE (:FMShadow {name: name, src: "copy"})
                   ) RETURN "done" AS status');

-- Only Alice and Bob should have shadows (Eve doesn't exist as FMPerson)
SELECT pdb_cypher('MATCH (s:FMShadow) RETURN s.name ORDER BY s.name');

-- ==============================================================================
-- Section 8: EXPLAIN shows correct plan for FOREACH + MATCH
-- ==============================================================================
SELECT _test_explain('FOREACH (name IN ["a","b"] |
  MATCH (n:FMPerson {name: name})
  SET n.x = true
) RETURN "done" AS status');

-- ==============================================================================
-- Section 9: A FOREACH body with only writes
-- ==============================================================================
SELECT pdb_cypher('FOREACH (name IN ["F1", "F2", "F3"] |
                     CREATE (:FMCompat {name: name})
                   ) RETURN "done" AS status');

SELECT pdb_cypher('MATCH (n:FMCompat) RETURN n.name ORDER BY n.name');

-- ==============================================================================
-- Section 10: Nested FOREACH
-- ==============================================================================
SELECT pdb_cypher('FOREACH (x IN [1, 2] |
                     FOREACH (y IN [10, 20] |
                       CREATE (:FMCell {x: x, y: y})
                     )
                   ) RETURN "done" AS status');

SELECT pdb_cypher('MATCH (c:FMCell) RETURN c.x, c.y ORDER BY c.x, c.y');

-- ==============================================================================
-- Section 11: FOREACH + MATCH with OPTIONAL MATCH
-- ==============================================================================
SELECT pdb_cypher('FOREACH (name IN ["Alice", "Charlie"] |
                     OPTIONAL MATCH (p:FMPerson {name: name})
                     SET p.opt_checked = true
                   ) RETURN "done" AS status');

SELECT pdb_cypher('MATCH (n:FMPerson) WHERE n.opt_checked = true RETURN n.name ORDER BY n.name');

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SELECT pdb_cypher('MATCH (n:FMPerson) DETACH DELETE n RETURN count(n) AS cnt');
SELECT pdb_cypher('MATCH (n:FMTeam) DETACH DELETE n RETURN count(n) AS cnt');
SELECT pdb_cypher('MATCH (n:FMTemp) DETACH DELETE n RETURN count(n) AS cnt');
SELECT pdb_cypher('MATCH (n:FMShadow) DETACH DELETE n RETURN count(n) AS cnt');
SELECT pdb_cypher('MATCH (n:FMCompat) DETACH DELETE n RETURN count(n) AS cnt');
SELECT pdb_cypher('MATCH (n:FMCell) DETACH DELETE n RETURN count(n) AS cnt');
