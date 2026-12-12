-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: the reserved namespace is TOP-LEVEL ONLY
--
-- `_id`/`_labels`/`_type`/`_start`/`_end` are reserved as top-level
-- property keys, because top-level property access is how identity is
-- read.  The same name nested inside a user value is ordinary data.
-- These cases pin that boundary in both directions: nested names store
-- and stay inert, top-level names still reject.
--
-- If a future change made reads fall through to stored values for
-- reserved keys, the "inert" half of this file is what would break —
-- which is the point of asserting it rather than assuming it.

SET client_min_messages TO warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Nested reserved names are accepted and inert
-- ==============================================================================
SELECT 'Test 1: nested _id stores as ordinary data' AS test;
SELECT * FROM pdb_cypher('
  CREATE (n:NestRsv94 {tag: "a", inner: {_id: 424242}})
  RETURN n.inner AS inner
');

-- id() and top-level _id answer the SYSTEM id; the nested value is just
-- data reachable at its own path.  The first two columns must agree and
-- must differ from the nested value.
SELECT 'Test 2: system identity wins; nested value is not identity' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:NestRsv94 {tag: "a"})
  RETURN (id(n) = n._id) AS sys_id_consistent,
         (n._id = n.inner._id) AS nested_is_identity,
         n.inner._id AS nested_value
');

-- A nested name inside an ARRAY element is likewise ordinary data.
SELECT 'Test 3: nested reserved name inside a list element' AS test;
SELECT * FROM pdb_cypher('
  CREATE (n:NestRsv94 {tag: "b", items: [{_id: 7}, {_type: "X"}]})
  RETURN n.items AS items
');

-- ==============================================================================
-- Nested _start/_end cannot redirect a pattern-created edge
-- ==============================================================================
SELECT 'Test 4: pattern derives endpoints; nested _start/_end ignored' AS test;
SELECT * FROM pdb_cypher('CREATE (a:NestRsv94 {tag: "src"}) RETURN a.tag AS t');
SELECT * FROM pdb_cypher('CREATE (b:NestRsv94 {tag: "dst"}) RETURN b.tag AS t');
SELECT * FROM pdb_cypher('
  MATCH (a:NestRsv94 {tag: "src"}), (b:NestRsv94 {tag: "dst"})
  CREATE (a)-[r:NESTRSVREL94 {meta: {_start: 999999, _end: 888888}}]->(b)
  RETURN startNode(r).tag AS s, endNode(r).tag AS e
');

-- ==============================================================================
-- The top-level reservation is unchanged
-- ==============================================================================
SELECT 'Test 5: top-level _id still rejects (CREATE)' AS test;
SELECT * FROM pdb_cypher('CREATE (n:NestRsv94 {_id: 5}) RETURN n');

SELECT 'Test 6: top-level _id still rejects (SET)' AS test;
SELECT * FROM pdb_cypher('MATCH (n:NestRsv94 {tag: "a"}) SET n = {_id: 5} RETURN n');

SELECT 'Test 7: top-level _start still rejects on an edge' AS test;
SELECT * FROM pdb_cypher('
  MATCH (a:NestRsv94 {tag: "src"})-[r:NESTRSVREL94]->(b:NestRsv94)
  SET r = {_start: 111}
  RETURN r
');

-- ==============================================================================
-- Cleanup (scoped)
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (n:NestRsv94) DETACH DELETE n RETURN count(*) AS deleted');
