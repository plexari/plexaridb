-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Variable-length patterns with a pre-bound relationship list.
--
-- openCypher: when the relationship variable of a var-length pattern
-- already holds a value (a list projected by an earlier WITH, or a
-- relationship variable reused from an earlier pattern), the pattern must
-- match exactly that relationship sequence.  An expansion that ignores
-- the binding matches every var-length pair in the graph (TCK Match4
-- [8]); and the pruner must count the var-length edge variable as a use,
-- or the WITH projection of the list is pruned as dead.
--
-- Data: VBRA -Y-> VBRB -Y-> VBRC   (one directed 2-hop chain)

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

DELETE FROM pdb_edges WHERE from_node BETWEEN 93800000 AND 93899999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 93800000 AND 93899999;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (93800001,'VBRA',ARRAY['VBRA'],'{"name":"a"}'),
 (93800002,'VBRB',ARRAY['VBRB'],'{"name":"b"}'),
 (93800003,'VBRC',ARRAY['VBRC'],'{"name":"c"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (93800001,93800001,93800002,'Y'),
 (93800002,93800002,93800003,'Y');

-- ====================================================================
-- 1. The TCK Match4 [8] shape: bind [r1, r2], then match the var-length
--    pattern against the bound list.  Exactly one row: (a)->(c).
--    Note the list is NOT returned — this also pins that the WITH
--    projection survives dead-variable pruning when its only use is as
--    the var-length edge variable.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first)-[rs*]->(second)
  RETURN first.name AS f, second.name AS s
$cy$);

-- ====================================================================
-- 2. Direction is honoured: the bound chain runs a->b->c, so matching
--    it with a left-pointing pattern yields nothing.
-- ====================================================================
SELECT count(*) AS no_reverse_match FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first)<-[rs*]-(second)
  RETURN first
$cy$);

-- ====================================================================
-- 3. Undirected pattern: both orientations of the chain match, giving
--    (a, c) and (c, a).
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first)-[rs*]-(second)
  RETURN first.name AS f, second.name AS s
  ORDER BY f
$cy$);

-- ====================================================================
-- 4. Hop bounds apply to the bound list's length: a 2-edge list cannot
--    satisfy *3.. and matches *1..2.
-- ====================================================================
SELECT count(*) AS too_short_for_3 FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first)-[rs*3..]->(second)
  RETURN first
$cy$);

SELECT count(*) AS fits_1_2 FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first)-[rs*1..2]->(second)
  RETURN first
$cy$);

-- ====================================================================
-- 5. A pre-bound source constrains the chain start: anchoring at b
--    cannot match a chain that starts at a.
-- ====================================================================
SELECT count(*) AS wrong_anchor FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first:VBRB)
  MATCH (first)-[rs*]->(second)
  RETURN first
$cy$);

SELECT * FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first:VBRA)
  MATCH (first)-[rs*]->(second)
  RETURN first.name AS f, second.name AS s
$cy$);

-- ====================================================================
-- 6. Edge-type filter applies to the bound relationships: the chain is
--    all :Y, so [rs:Z*] matches nothing and [rs:Y*] matches.
-- ====================================================================
SELECT count(*) AS wrong_type FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first)-[rs:Z*]->(second)
  RETURN first
$cy$);

SELECT * FROM pdb_cypher($cy$
  MATCH (:VBRA)-[r1]->()-[r2]->()
  WITH [r1, r2] AS rs LIMIT 1
  MATCH (first)-[rs:Y*]->(second)
  RETURN first.name AS f, second.name AS s
$cy$);

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 93800000 AND 93899999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 93800000 AND 93899999;
