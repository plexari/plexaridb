-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Two independent OPTIONAL MATCH legs off the same anchor, then aggregate.
--
-- openCypher evaluates the two OPTIONAL MATCH clauses sequentially as
-- left-outer-joins, so the working table before RETURN holds one row per
-- (anchor, leg1-match, leg2-match) tuple — the Cartesian product of the two
-- legs' matches. Duplication-sensitive aggregates (sum, non-distinct count,
-- avg, collect) are therefore MULTIPLIED by the other leg's fan-out. This is
-- spec-faithful bag semantics: Neo4j returns the same multiplied values for
-- this un-rewritten query (verified against Neo4j 5 on identical data).
--
-- These values are pinned on purpose: any plan for this shape must return
-- them exactly.  A plan may avoid building the product, but it may not
-- "un-multiply" the aggregates; that would differ from openCypher and
-- Neo4j, and a query that wants the per-leg sum puts a WITH between the
-- legs.
--
-- plexaridb_cypher_optional.sql puts a WITH between the legs, which
-- aggregates leg 1 before leg 2 runs; this file covers the shape without it.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ====================================================================
-- Deterministic data (scoped, unique labels + id range):
--   ML_A1: 3 tickets, 2 refunds @ 100   (both legs non-empty -> product)
--   ML_A2: 0 tickets, 1 refund  @ 50    (leg1 empty -> no multiplication)
--   ML_A3: 2 tickets, 0 refunds         (leg2 empty -> sum over nothing)
--   ML_A4: 0 tickets, 0 refunds         (OPTIONAL null-row: anchor kept)
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 95000000 AND 95999999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 95000000 AND 95999999;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (95000001,'MLAnchor',ARRAY['MLAnchor'],'{"id":1}'),
 (95000002,'MLAnchor',ARRAY['MLAnchor'],'{"id":2}'),
 (95000003,'MLAnchor',ARRAY['MLAnchor'],'{"id":3}'),
 (95000004,'MLAnchor',ARRAY['MLAnchor'],'{"id":4}');

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 95001000+g,'MLTicket',ARRAY['MLTicket'],'{}' FROM generate_series(1,5) g;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (95002001,'MLRefund',ARRAY['MLRefund'],'{"amt":100}'),
 (95002002,'MLRefund',ARRAY['MLRefund'],'{"amt":100}'),
 (95002003,'MLRefund',ARRAY['MLRefund'],'{"amt":50}');

-- ticket edges: A1 gets 3 (1001..1003), A3 gets 2 (1004..1005);
-- refund edges: A1 gets 2@100, A2 gets 1@50.
-- pdb_edges.edge_id has no default, so assign explicit ids.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 95000000 + row_number() OVER (), f, t, et
FROM (VALUES
 (95001001,95000001,'ML_TICKET'),(95001002,95000001,'ML_TICKET'),(95001003,95000001,'ML_TICKET'),
 (95001004,95000003,'ML_TICKET'),(95001005,95000003,'ML_TICKET'),
 (95002001,95000001,'ML_REFUND'),(95002002,95000001,'ML_REFUND'),
 (95002003,95000002,'ML_REFUND')) v(f,t,et);

-- ====================================================================
-- 1. The canonical query: count(DISTINCT) + sum over two OPTIONAL legs.
--    DISTINCT is product-invariant (tickets = true count); sum IS
--    multiplied by the ticket fan-out (A1: 200 * 3 = 600).
--    Pinned == Neo4j 5 on identical data.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (a:MLAnchor)
  OPTIONAL MATCH (t:MLTicket)-[:ML_TICKET]->(a)
  OPTIONAL MATCH (rf:MLRefund)-[:ML_REFUND]->(a)
  RETURN a.id AS aid, count(DISTINCT t) AS tickets, sum(rf.amt) AS refund_total
  ORDER BY a.id
$cy$);

-- ====================================================================
-- 2. Non-distinct aggregates show the full product fan-out:
--    A1: count(t)=6 and count(rf.amt)=6 (3 tickets x 2 refunds).
--    Pinned == Neo4j 5.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (a:MLAnchor)
  OPTIONAL MATCH (t:MLTicket)-[:ML_TICKET]->(a)
  OPTIONAL MATCH (rf:MLRefund)-[:ML_REFUND]->(a)
  RETURN a.id AS aid,
         count(t)      AS tickets_nondistinct,
         count(rf.amt) AS refunds_counted,
         sum(rf.amt)   AS refund_total
  ORDER BY a.id
$cy$);

-- ====================================================================
-- 3. Null-row / empty-leg behavior in isolation:
--    A4 has neither leg -> one row, count 0, sum over nothing.
--    A3 has tickets but no refunds; A2 has a refund but no tickets.
--    Confirms OPTIONAL keeps the anchor when a leg is empty.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (a:MLAnchor)
  OPTIONAL MATCH (t:MLTicket)-[:ML_TICKET]->(a)
  OPTIONAL MATCH (rf:MLRefund)-[:ML_REFUND]->(a)
  RETURN a.id AS aid,
         count(DISTINCT t)  AS distinct_tickets,
         count(DISTINCT rf) AS distinct_refunds
  ORDER BY a.id
$cy$);

-- ====================================================================
-- 4. The WITH-rewrite a user would use to get the un-multiplied sum.
--    Aggregating leg 1 behind a WITH collapses it before leg 2 fans out,
--    so refund_total is the TRUE per-anchor sum (A1: 200, not 600).
--    This documents the intended idiom and contrasts it with #1.
-- ====================================================================
SELECT * FROM pdb_cypher($cy$
  MATCH (a:MLAnchor)
  OPTIONAL MATCH (t:MLTicket)-[:ML_TICKET]->(a)
  WITH a, count(DISTINCT t) AS tickets
  OPTIONAL MATCH (rf:MLRefund)-[:ML_REFUND]->(a)
  RETURN a.id AS aid, tickets, sum(rf.amt) AS refund_total
  ORDER BY a.id
$cy$);

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 95000000 AND 95999999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 95000000 AND 95999999;
