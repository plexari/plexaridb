-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- TRAIL semantics across pattern elements: a variable-length segment must
-- not re-traverse a relationship bound by another element of the same
-- path pattern (here the bound [r] between two [*0..1] segments).
--
-- Segments that expanded freely, re-using r, would count 84 instead of
-- 32 for openCypher TCK scenario Match4 [7] (36+24+24 without the
-- exclusion, 16+8+8 with it).  All pinned values below match Neo4j 5 on
-- identical data.
--
-- Data: VTS chain  s0 -E-> s1 -E-> s2 -E-> s3

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

DELETE FROM pdb_edges WHERE from_node BETWEEN 93810000 AND 93819999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 93810000 AND 93819999;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (93810000,'VTS',ARRAY['VTS'],'{"i":0}'),
 (93810001,'VTS',ARRAY['VTS'],'{"i":1}'),
 (93810002,'VTS',ARRAY['VTS'],'{"i":2}'),
 (93810003,'VTS',ARRAY['VTS'],'{"i":3}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (93810001,93810000,93810001,'VTSE'),
 (93810002,93810001,93810002,'VTSE'),
 (93810003,93810002,93810003,'VTSE');

-- ====================================================================
-- 1. The TCK Match4 [7] shape.  32, not 84.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH ()-[r:VTSE]-()
  MATCH p = (n)-[*0..1]-()-[r]-()-[*0..1]-(m)
  RETURN count(p) AS c
$cy$);

-- ====================================================================
-- 2. Minimal form: one var segment beside the bound middle edge.
--    r = s1-s2; the 1-hop into either endpoint must not use r:
--    only e1 (into s1) and e3 (into s2) qualify -> 2.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (a:VTS {i:1})-[r:VTSE]-(b:VTS {i:2})
  MATCH (n)-[*1..1]-(x)-[r]-(y)
  RETURN count(*) AS beside_bound
$cy$);

-- ====================================================================
-- 3. The exclusion is per-relationship, not per-type: with r = the END
--    edge (s0-s1), the segment into s0 has no non-r edge -> only the
--    zero-hop start contributes on that side.
--    (n)-[*0..1]-(x)-[r]-(y): orientations of r give x=s0 (segment
--    options: zero-hop only -> 1) and x=s1 (zero-hop or e2 -> 2) = 3.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (a:VTS {i:0})-[r:VTSE]-(b:VTS {i:1})
  MATCH (n)-[*0..1]-(x)-[r]-(y)
  RETURN count(*) AS end_edge
$cy$);

-- ====================================================================
-- 4. Two fixed-length relationships keep their uniqueness:
--    undirected 2-hop walks with r1 <> r2 on the 3-edge chain = 4.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (a:VTS)-[r1:VTSE]-(b)-[r2:VTSE]-(c)
  RETURN count(*) AS fixed_fixed
$cy$);

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 93810000 AND 93819999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 93810000 AND 93819999;
