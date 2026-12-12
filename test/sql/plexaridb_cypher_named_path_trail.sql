-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Named paths over variable-length segments with TRAIL semantics.
--
-- Under TRAIL semantics a path may visit a node twice; only its
-- relationships must be distinct.  A named path (MATCH p = ...) over a
-- variable-length segment is built from each match's own sequence of
-- edges, so a path that revisits a node is returned like any other.  A
-- path rebuilt from a parent map keyed by node could not hold a node twice
-- and would lose those paths.  Every pinned value matches Neo4j 5 on the
-- same data.
--
-- Data: hub with parallel edges
--   mid -E-> start,  mid -E-> end (x2),  mid -E-> other (x2)

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

DELETE FROM pdb_edges WHERE from_node BETWEEN 93820000 AND 93829999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 93820000 AND 93829999;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (93820001,'NptStart',ARRAY['NptStart'],'{}'),
 (93820002,'NptEnd',ARRAY['NptEnd'],'{}'),
 (93820003,'NptMid',ARRAY['NptMid'],'{}'),
 (93820004,'NptOther',ARRAY['NptOther'],'{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (93820001,93820003,93820001,'NPT_E'),
 (93820002,93820003,93820002,'NPT_E'),
 (93820003,93820003,93820002,'NPT_E'),
 (93820004,93820003,93820004,'NPT_E'),
 (93820005,93820003,93820004,'NPT_E');

-- ====================================================================
-- 1. The openCypher TCK's Match6 scenario 14: every valid 3-hop trail
--    from mid to the end node revisits mid (mid->other->mid->end), so a
--    path that refused to revisit a node would find none.  The count is
--    2 orders of the two other-edges x 2 end edges = 4 paths.
-- ====================================================================
SELECT count(*) AS named_trail_paths FROM pdb_cypher($cy$
  MATCH topRoute = (:NptStart)<-[:NPT_E]-()-[:NPT_E*3..3]-(:NptEnd)
  RETURN topRoute
$cy$);

-- ====================================================================
-- 2. The paths include the fixed-hop prefix and have the right length:
--    9 elements = 5 nodes + 4 relationships (1 fixed + 3 var).
--    length(p) counts relationships = 4.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH topRoute = (:NptStart)<-[:NPT_E]-()-[:NPT_E*3..3]-(:NptEnd)
  RETURN DISTINCT length(topRoute) AS len
$cy$);

-- (The count in test 1 also holds relationship uniqueness within the
--  path: if an edge could repeat, trails that reuse one, such as
--  mid->end->mid->end over a single end edge, would add rows to the 4
--  that Neo4j returns.)

-- ====================================================================
-- 4. A named variable-length segment that may have zero length still
--    extends the fixed prefix (the openCypher TCK's Match6 scenario 17):
--    p = (a)-[:K]->(b)-[:F*0..1]->(c) returns both the prefix-only path
--    and the extended one.
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 93830000 AND 93839999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 93830000 AND 93839999;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (93830001,'NptA',ARRAY['NptA'],'{"name":"A"}'),
 (93830002,'NptB',ARRAY['NptB'],'{"name":"B"}'),
 (93830003,'NptC',ARRAY['NptC'],'{"name":"C"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (93830001,93830001,93830002,'NPT_K'),
 (93830002,93830002,93830003,'NPT_F');

SELECT * FROM pdb_cypher($cy$
  MATCH p = (:NptA)-[:NPT_K]->()-[:NPT_F*0..1]->(x)
  RETURN length(p) AS len
  ORDER BY len
$cy$);

-- ====================================================================
-- 5. Same-length alternate trails must survive destination/edge
--    predicates.  Diamond + tail:
--      alice->bob->dave->eve   (all edges w=1)
--      alice->carol->dave->eve (alice->carol has w=2)
--    A parent map keyed by node would collapse the two 3-hop trails
--    into one row and could stitch a route such as [alice, dave, eve]
--    whose consecutive pairs are not edges.  Neo4j 5 returns one row per
--    distinct trail; alice->dave does not exist, so a stitched route
--    would show in the output below.
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 93840000 AND 93849999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 93840000 AND 93849999;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (93840001,'NptVlp',ARRAY['NptVlp'],'{"name":"alice"}'),
 (93840002,'NptVlp',ARRAY['NptVlp'],'{"name":"bob"}'),
 (93840003,'NptVlp',ARRAY['NptVlp'],'{"name":"carol"}'),
 (93840004,'NptVlp',ARRAY['NptVlp'],'{"name":"dave"}'),
 (93840005,'NptVlp',ARRAY['NptVlp'],'{"name":"eve"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (93840001,93840001,93840002,'NPT_VLP','{"w":1}'),
 (93840002,93840001,93840003,'NPT_VLP','{"w":2}'),
 (93840003,93840002,93840004,'NPT_VLP','{"w":1}'),
 (93840004,93840003,93840004,'NPT_VLP','{"w":1}'),
 (93840005,93840004,93840005,'NPT_VLP','{"w":1}');

-- 5a. An inline predicate on the destination of a named path: Neo4j
--     returns 2 rows,
--     one per trail ([alice,bob,dave,eve] and [alice,carol,dave,eve]).
SELECT * FROM pdb_cypher($cy$
  MATCH p = (a:NptVlp {name:'alice'})-[:NPT_VLP*3..3]->(e:NptVlp {name:'eve'})
  RETURN [n IN nodes(p) | n.name] AS route
  ORDER BY route
$cy$);

-- 5b. Same shape with the predicate as a WHERE clause: identical rows.
SELECT * FROM pdb_cypher($cy$
  MATCH p = (a:NptVlp {name:'alice'})-[:NPT_VLP*3..3]->(e:NptVlp)
  WHERE e.name = 'eve'
  RETURN [n IN nodes(p) | n.name] AS route
  ORDER BY route
$cy$);

-- 5c. Relationship-variable form (no named path): still one row per
--     trail, both of length 3 (Neo4j returns 2 rows here too).
SELECT * FROM pdb_cypher($cy$
  MATCH (a:NptVlp {name:'alice'})-[r:NPT_VLP*3..3]->(e:NptVlp {name:'eve'})
  RETURN size(r) AS hops, e.name AS dst
$cy$);

-- 5d. Inline properties on a variable-length edge apply to EVERY
--     relationship of the
--     path (Neo4j semantics): {w:1} excludes the carol trail (its
--     first edge has w=2), keeping exactly the bob route.
SELECT * FROM pdb_cypher($cy$
  MATCH p = (a:NptVlp {name:'alice'})-[:NPT_VLP*3..3 {w:1}]->(e:NptVlp {name:'eve'})
  RETURN [n IN nodes(p) | n.name] AS route
$cy$);

-- 5e. Inline edge properties that match no edge give zero paths.
SELECT count(*) AS no_paths FROM pdb_cypher($cy$
  MATCH p = (a:NptVlp {name:'alice'})-[:NPT_VLP*3..3 {w:9}]->(e:NptVlp {name:'eve'})
  RETURN p
$cy$);

-- 5f. No route is stitched together: there is no 2-hop trail from alice
--     to eve (a node-keyed parent map would invent [alice,dave,eve]), so
--     the count is zero.
SELECT count(*) AS two_hop_paths FROM pdb_cypher($cy$
  MATCH p = (a:NptVlp {name:'alice'})-[:NPT_VLP*2..2]->(e:NptVlp {name:'eve'})
  RETURN p
$cy$);

-- ====================================================================
-- Relationship uniqueness holds within one MATCH clause, not across
-- clauses, on every execution path: a later MATCH or OPTIONAL MATCH that
-- continues from a bound variable may reuse an earlier clause's edges,
-- and a fast path that binds one hop per source must still keep the edges
-- of its own clause distinct.  The data is a W274K cycle 1-2-3-4, a
-- parallel pair 1->2, a self-loop on 3, a chord 2->4, and W274L edges to
-- two W274C nodes.  Each query runs at the defaults and with five fast
-- paths switched off, and the answers must agree; queries 1, 2, 3 and 5
-- are also counted by SQL.  W274P/W274C/W274K/W274L and the 938500xx ids
-- are this section's.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 93850000 + g, 'W274P', ARRAY['W274P'], jsonb_build_object('id', g) FROM generate_series(1, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (93850011, 'W274C', ARRAY['W274C'], '{"id": 11}'),
 (93850012, 'W274C', ARRAY['W274C'], '{"id": 12}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (93850101, 93850001, 93850002, 'W274K', '{}'), (93850102, 93850001, 93850002, 'W274K', '{}'),
 (93850103, 93850002, 93850003, 'W274K', '{}'), (93850104, 93850003, 93850004, 'W274K', '{}'),
 (93850105, 93850004, 93850001, 'W274K', '{}'), (93850106, 93850003, 93850003, 'W274K', '{}'),
 (93850107, 93850002, 93850004, 'W274K', '{}'),
 (93850111, 93850001, 93850011, 'W274L', '{}'), (93850112, 93850002, 93850011, 'W274L', '{}'),
 (93850113, 93850003, 93850012, 'W274L', '{}'), (93850114, 93850005, 93850012, 'W274L', '{}');
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
RESET client_min_messages;
CREATE TEMP TABLE w274_q (o int, q text);
INSERT INTO w274_q VALUES
 (1, 'MATCH (a:W274P)-[:W274K]->(b)-[:W274K]->(c) RETURN count(*) AS n'),
 (2, 'MATCH (a:W274P)-[:W274K]->(b) MATCH (b)-[:W274K]->(c) RETURN count(*) AS n'),
 (3, 'MATCH (a:W274P)--(n1)-[:W274K]->(n2) RETURN count(*) AS n'),
 (4, 'MATCH (a:W274P)-[r1:W274K]-(n2) OPTIONAL MATCH (n2)<-[r3:W274K]-(n4)-[r5:W274L]->(n6) RETURN count(*) AS n, count(r5) AS m'),
 (5, 'MATCH (a:W274P)<-[:W274K]-(n1) MATCH (a)-[:W274K]->(n2) RETURN count(n2) AS n'),
 (6, 'MATCH (a:W274P {id: 3})-[:W274K]->(n1)<-[:W274K]-(n2:W274P) RETURN DISTINCT n2.id AS lid ORDER BY lid LIMIT 3'),
 (7, 'MATCH (a:W274C)-[:W274L]-(n1:W274P)-[:W274K]->(n2:W274P)<-[:W274K]-(n3) RETURN count(*) AS n');
CREATE TEMP TABLE w274_def AS SELECT q.o, string_agg(r::text, ' ') AS r FROM w274_q q, LATERAL pdb_cypher(q.q) r GROUP BY q.o;
SET plexaridb.count_store_paths = off;
SET plexaridb.exec_native_chain = off;
SET plexaridb.opt_partial_collapse = off;
SET plexaridb.expand_csr_topology = off;
SET plexaridb.opt_sortlimit_distinct = off;
CREATE TEMP TABLE w274_off AS SELECT q.o, string_agg(r::text, ' ') AS r FROM w274_q q, LATERAL pdb_cypher(q.q) r GROUP BY q.o;
RESET plexaridb.count_store_paths;
RESET plexaridb.exec_native_chain;
RESET plexaridb.opt_partial_collapse;
RESET plexaridb.expand_csr_topology;
RESET plexaridb.opt_sortlimit_distinct;
SELECT d.o, d.r AS w274_defaults, d.r = f.r AS w274_tiers_agree FROM w274_def d JOIN w274_off f USING (o) ORDER BY d.o;
-- The counts by SQL over the edges (k holds the W274K edges).  A self-loop
-- matches once undirected; edges must differ within one clause, not
-- across clauses.
WITH k AS (SELECT edge_id, from_node f, to_node t FROM pdb_edges WHERE edge_type = 'W274K'),
     e AS (SELECT edge_id, from_node f, to_node t FROM pdb_edges WHERE edge_type IN ('W274K', 'W274L')),
     p AS (SELECT node_id FROM pdb_nodes WHERE node_type = 'W274P')
SELECT (SELECT count(*) FROM k k1 JOIN k k2 ON k2.f = k1.t AND k2.edge_id <> k1.edge_id WHERE k1.f IN (SELECT node_id FROM p)) AS w274_s1,
       (SELECT count(*) FROM k k1 JOIN k k2 ON k2.f = k1.t WHERE k1.f IN (SELECT node_id FROM p)) AS w274_s2,
       (SELECT count(*) FROM (SELECT edge_id, t AS n1, f AS a FROM e UNION ALL SELECT edge_id, f, t FROM e WHERE f <> t) h
          JOIN k k2 ON k2.f = h.n1 AND k2.edge_id <> h.edge_id WHERE h.a IN (SELECT node_id FROM p)) AS w274_s3,
       (SELECT sum(i.c * o.c) FROM (SELECT t AS a, count(*) c FROM k GROUP BY 1) i
          JOIN (SELECT f AS a, count(*) c FROM k GROUP BY 1) o USING (a) WHERE a IN (SELECT node_id FROM p)) AS w274_s5;
DROP TABLE w274_q, w274_def, w274_off;
DELETE FROM pdb_edges WHERE edge_type IN ('W274K', 'W274L');
DELETE FROM pdb_nodes WHERE node_type IN ('W274P', 'W274C');

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 93820000 AND 93849999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 93820000 AND 93849999;
