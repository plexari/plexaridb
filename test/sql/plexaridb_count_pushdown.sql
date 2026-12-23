-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Cypher counts: the fast paths that answer count() without building every
-- row (through indexes, the graph store and the counts it keeps), each
-- checked against the SQL path.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Setup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'Movie', '{"title": "Matrix"}'::jsonb);
SELECT pdb_create_node(5, 'Movie', '{"title": "Inception"}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(1, 4, 'WATCHED', '{}'::jsonb);

-- ============================================================
-- Section 1: Count all nodes
-- ============================================================
SELECT 'Section 1: count all nodes' AS section;

SELECT * FROM pdb_cypher('MATCH (n) RETURN count(n)');

-- ============================================================
-- Section 2: Count by label
-- ============================================================
SELECT 'Section 2: count by label' AS section;

SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN count(n)');
SELECT * FROM pdb_cypher('MATCH (n:Movie) RETURN count(n)');

-- ============================================================
-- Section 3: count(*)
-- ============================================================
SELECT 'Section 3: count star' AS section;

SELECT * FROM pdb_cypher('MATCH (n) RETURN count(*)');
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN count(*)');

-- ============================================================
-- Section 4: Count with inline property filter
-- ============================================================
SELECT 'Section 4: inline property filter' AS section;

SELECT * FROM pdb_cypher('MATCH (n:Person {name: ''Alice''}) RETURN count(n)');

-- ============================================================
-- Section 5: Count with WHERE clause
-- ============================================================
SELECT 'Section 5: WHERE clause' AS section;

SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.age > 28 RETURN count(n)');

-- ============================================================
-- Section 6: MVCC correctness (in-transaction count)
-- ============================================================
SELECT 'Section 6: MVCC correctness' AS section;

-- Add a node in a transaction and verify count includes it
BEGIN;
SELECT pdb_create_node(6, 'Person', '{"name": "Diana"}'::jsonb);
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN count(n)');
ROLLBACK;
-- After rollback, count should be back to original
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN count(n)');

-- ============================================================
-- Section 7: Count with edges (ensure Expand path still works)
-- ============================================================
SELECT 'Section 7: count with edges' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN count(b)');

-- ====================================================================
-- COUNT over a MATCH pattern: the executor writes the count as one SQL
-- statement that joins the graph tables.
-- ====================================================================

-- Setup: three C667 nodes joined by three C667K edges.
SELECT pdb_create_node(66701, 'C667', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(66702, 'C667', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(66703, 'C667', '{"name": "Charlie"}'::jsonb);
SELECT pdb_create_edge(66701, 66702, 'C667K', '{}'::jsonb);
SELECT pdb_create_edge(66701, 66703, 'C667K', '{}'::jsonb);
SELECT pdb_create_edge(66702, 66703, 'C667K', '{}'::jsonb);

-- COUNT with label
SELECT * FROM pdb_cypher('MATCH (n:C667) RETURN count(n)');

-- COUNT with pattern
SELECT * FROM pdb_cypher('MATCH (a:C667)-[:C667K]->(b) RETURN count(b)');

-- COUNT(*) with pattern
SELECT * FROM pdb_cypher('MATCH (a:C667)-[:C667K]->(b) RETURN count(*)');

-- GROUP BY + COUNT
SELECT * FROM pdb_cypher('MATCH (a:C667)-[:C667K]->(b) RETURN a.name, count(b) AS deg ORDER BY a.name');

-- COUNT with WHERE
SELECT * FROM pdb_cypher('MATCH (n:C667) WHERE n.name > "A" RETURN count(n)');

-- Cleanup of the C667 nodes and edges.
DELETE FROM pdb_edges WHERE from_node BETWEEN 66701 AND 66703;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 66701 AND 66703;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- ====================================================================
-- Anchored source: MATCH (p {id: N})-[:T]->(x) RETURN count(*).  The
-- node scan finds a start node anchored on its id with one lookup, so the
-- COUNT-over-MATCH pushdown declines and the general executor counts,
-- rather than restating the inline id as a JSONB cast that no index
-- serves.  The test checks the count, and that it equals the number of
-- rows the same pattern returns.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type = 'CP84I';
DELETE FROM pdb_nodes WHERE node_type IN ('CP84P','CP84T');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (840001,'CP84P',ARRAY['CP84P'],'{"id": 840001}'),
 (840002,'CP84P',ARRAY['CP84P'],'{"id": 840002}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 840100+g, 'CP84T', ARRAY['CP84T'], jsonb_build_object('id', 840100+g) FROM generate_series(1,7) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 845000+g, CASE WHEN g <= 5 THEN 840001 ELSE 840002 END, 840100+g, 'CP84I' FROM generate_series(1,7) g;
SELECT pdb_cypher($Q$MATCH (p:CP84P {id: 840001})-[:CP84I]->(t:CP84T) RETURN count(*) AS n$Q$) AS cp84_anchored_count;
SELECT pdb_cypher($Q$MATCH (p:CP84P {id: 840001})-[:CP84I]->(t:CP84T) RETURN count(DISTINCT t) AS n$Q$) AS cp84_anchored_distinct;
SELECT count(*) AS cp84_row_form FROM pdb_cypher($Q$MATCH (p:CP84P {id: 840001})-[:CP84I]->(t:CP84T) RETURN t.id AS i$Q$);
-- Without the anchor the pushdown answers, counting both CP84P nodes' edges.
SELECT pdb_cypher($Q$MATCH (p:CP84P)-[:CP84I]->(t:CP84T) RETURN count(*) AS n$Q$) AS cp84_label_count;
DELETE FROM pdb_edges WHERE edge_type = 'CP84I';
DELETE FROM pdb_nodes WHERE node_type IN ('CP84P','CP84T');

-- ====================================================================
-- Counts answered without building rows.  (1) A hop whose input is not a
-- bare node scan counts through a set-returning function over the CSR
-- (compressed sparse row) adjacency, counting each source node as many
-- times as it arrives; (2) count(DISTINCT b) over a variable-length expand
-- that the store answers level by level is the number of distinct nodes
-- reached; (3) a directed count of one edge type reads the per-type edge
-- count the build records.  Each comparison runs with
-- plexaridb.count_store_paths on and off.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('CP85K','CP85C');
DELETE FROM pdb_nodes WHERE node_type IN ('CP85P','CP85M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 850000+g, 'CP85P', ARRAY['CP85P'], jsonb_build_object('id', 850000+g) FROM generate_series(1,6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 850100+g, 'CP85M', ARRAY['CP85M'], jsonb_build_object('id', 850100+g, 'len', g) FROM generate_series(1,12) g;
-- Friendships run in mixed directions, and 850006 has a self-loop.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (855001, 850001, 850002, 'CP85K'), (855002, 850003, 850001, 'CP85K'), (855003, 850002, 850003, 'CP85K'),
 (855004, 850002, 850004, 'CP85K'), (855005, 850004, 850005, 'CP85K'), (855006, 850006, 850006, 'CP85K');
-- Messages point at their creator: 850002 has 5, 850003 has 4, 850004 has
-- 3 and 850001 has none.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 855100+g, 850100+g, CASE WHEN g <= 5 THEN 850002 WHEN g <= 9 THEN 850003 ELSE 850004 END, 'CP85C'
FROM generate_series(1,12) g;
SELECT public.test_store_build() AS cp85_built;
SET plexaridb.expand_csr_topology = on;
CREATE TEMP TABLE cp85 (q text, mode text, r jsonb);
DO $D$
DECLARE m text; qn text; q text;
BEGIN
  FOREACH qn IN ARRAY ARRAY['chain','chain_dup','chain_label','chain_where','chain_distinct','fr12','fr23','fr_two','etype','etype_labeled','etype_undirected','etype_loop_undirected'] LOOP
    FOREACH m IN ARRAY ARRAY['store','rows'] LOOP
      IF m = 'store' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      q := CASE qn
        WHEN 'chain' THEN $Q$MATCH (p:CP85P {id: 850001})-[:CP85K]-(f) WITH f MATCH (f)<-[:CP85C]-(m) RETURN count(m) AS n$Q$
        -- The two-hop walk reaches 850002, 850003 and 850004 once each (it may not reuse its first edge), so count(*) equals count(DISTINCT m)
        WHEN 'chain_dup' THEN $Q$MATCH (p:CP85P {id: 850001})-[:CP85K]-(x)-[:CP85K]-(f) WITH f MATCH (f)<-[:CP85C]-(m) RETURN count(*) AS n$Q$
        WHEN 'chain_label' THEN $Q$MATCH (p:CP85P {id: 850001})-[:CP85K]-(f) WITH f MATCH (f)<-[:CP85C]-(m:CP85M) RETURN count(m) AS n$Q$
        WHEN 'chain_where' THEN $Q$MATCH (p:CP85P {id: 850001})-[:CP85K]-(f) WITH f MATCH (f)<-[:CP85C]-(m) WHERE m.len > 3 RETURN count(m) AS n$Q$
        WHEN 'chain_distinct' THEN $Q$MATCH (p:CP85P {id: 850001})-[:CP85K]-(x)-[:CP85K]-(f) WITH f MATCH (f)<-[:CP85C]-(m) RETURN count(DISTINCT m) AS n$Q$
        WHEN 'fr12' THEN $Q$MATCH (p:CP85P {id: 850001})-[:CP85K*1..2]-(b) RETURN count(DISTINCT b) AS n$Q$
        WHEN 'fr23' THEN $Q$MATCH (p:CP85P {id: 850001})-[:CP85K*2..3]-(b) RETURN count(DISTINCT b) AS n$Q$
        WHEN 'fr_two' THEN $Q$MATCH (p:CP85P) WHERE p.id IN [850001, 850005] MATCH (p)-[:CP85K*1..2]-(b:CP85P) RETURN count(DISTINCT b) AS n$Q$
        WHEN 'etype' THEN $Q$MATCH ()-[r:CP85K]->() RETURN count(r) AS n$Q$
        WHEN 'etype_labeled' THEN $Q$MATCH (:CP85M)-[r:CP85C]->(:CP85P) RETURN count(*) AS n$Q$
        WHEN 'etype_undirected' THEN $Q$MATCH ()-[r:CP85K]-() RETURN count(r) AS n$Q$
        ELSE $Q$MATCH (a:CP85P {id: 850006})-[r:CP85K]-(b) RETURN count(r) AS n$Q$ END;
      INSERT INTO cp85 SELECT qn, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT q,
       (SELECT r->>'n' FROM cp85 d WHERE d.q = x.q AND mode = 'store') AS store_n,
       (SELECT r->>'n' FROM cp85 d WHERE d.q = x.q AND mode = 'rows') AS rows_n,
       (SELECT r->>'n' FROM cp85 d WHERE d.q = x.q AND mode = 'store') = (SELECT r->>'n' FROM cp85 d WHERE d.q = x.q AND mode = 'rows') AS same
FROM (SELECT DISTINCT q FROM cp85) x ORDER BY q COLLATE "C";
-- The three store paths each record a hit; the undirected edge-type count
-- runs without the store and records none.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (p:CP85P {id: 850001})-[:CP85K]-(f) WITH f MATCH (f)<-[:CP85C]-(m) RETURN count(m) AS n$Q$) AS cp85_chain;
SELECT pdb_cypher($Q$MATCH (p:CP85P {id: 850001})-[:CP85K*1..2]-(b) RETURN count(DISTINCT b) AS n$Q$) AS cp85_frontier;
SELECT pdb_cypher($Q$MATCH ()-[r:CP85K]->() RETURN count(r) AS n$Q$) AS cp85_etype;
SELECT pdb_count_store_hits() AS cp85_store_hits;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH ()-[r:CP85K]-() RETURN count(r) AS n$Q$) AS cp85_undirected;
SELECT pdb_count_store_hits() AS cp85_undirected_hits;
DELETE FROM pdb_edges WHERE edge_type IN ('CP85K','CP85C');
DELETE FROM pdb_nodes WHERE node_type IN ('CP85P','CP85M');
SELECT public.test_store_build() IS NOT NULL AS cp85_cleanup_rebuild;

-- ============================================================================
-- Degree counts: a count grouped by the SOURCE of one hop of one edge type
-- is the length of that node's run for the edge type.  The data: persons
-- p1..p5 (grp 'a' or 'b', each shared by several), messages m1..m3.  The
-- CP86K edges, read undirected, hold a SELF-LOOP on p1, a MULTI-EDGE
-- p1->p2 (twice), a reciprocal pair p2<->p3, and one edge to a CP86Q
-- node, so the edge type alone does not prove that the far end is a
-- CP86P; CP86C edges run directed from messages to persons, so their far
-- end is always a CP86P.  Every shape runs with the store on and off
-- (plexaridb.count_store_paths), and the rows must be identical.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('CP86K','CP86C');
DELETE FROM pdb_nodes WHERE node_type IN ('CP86P','CP86M','CP86Q');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 880000+g, 'CP86P', ARRAY['CP86P'],
       jsonb_build_object('id', 880000+g, 'name', 'p' || g,
                          'grp', CASE WHEN g <= 2 THEN 'a' ELSE 'b' END)
FROM generate_series(1,5) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (880101,'CP86M',ARRAY['CP86M'],'{"id":880101}'),
 (880102,'CP86M',ARRAY['CP86M'],'{"id":880102}'),
 (880103,'CP86M',ARRAY['CP86M'],'{"id":880103}'),
 (880201,'CP86Q',ARRAY['CP86Q'],'{"id":880201}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (885001, 880001, 880001, 'CP86K'),   -- self-loop on p1
 (885002, 880001, 880002, 'CP86K'),   -- p1->p2, ...
 (885003, 880001, 880002, 'CP86K'),   -- ... a second time (a multi-edge)
 (885004, 880002, 880003, 'CP86K'),   -- a reciprocal pair, ...
 (885005, 880003, 880002, 'CP86K'),   -- ... p2<->p3
 (885006, 880003, 880004, 'CP86K'),
 (885007, 880004, 880201, 'CP86K'),   -- p4 -> Q, so a CP86K edge can end at a non-CP86P node
 (885101, 880101, 880001, 'CP86C'),
 (885102, 880102, 880001, 'CP86C'),
 (885103, 880103, 880002, 'CP86C');
SELECT public.test_store_build() AS cp86_built;
SET plexaridb.expand_csr_topology = on;
CREATE TEMP TABLE cp86 (q text, mode text, r jsonb);
DO $D$
DECLARE m text; qn text; q text;
BEGIN
  FOREACH qn IN ARRAY ARRAY['node_undirected','prop_id','prop_shared','dir_out','dir_in','dst_implied','dst_checked','distinct_node','distinct_prop_rowpath','chained','topk'] LOOP
    FOREACH m IN ARRAY ARRAY['store','rows'] LOOP
      IF m = 'store' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      q := CASE qn
        -- p1: the self-loop (counted once) + p2 twice = 3; p2: p1 twice + p3 twice = 4
        WHEN 'node_undirected' THEN $Q$MATCH (p:CP86P)-[:CP86K]-(f) RETURN p.name AS k, count(f) AS n ORDER BY k$Q$
        WHEN 'prop_id' THEN $Q$MATCH (p:CP86P)-[:CP86K]-(f) RETURN p.id AS k, count(*) AS n ORDER BY k$Q$
        -- grp 'a' = p1 (3) + p2 (4) = 7
        WHEN 'prop_shared' THEN $Q$MATCH (p:CP86P)-[:CP86K]-(f) RETURN p.grp AS k, count(f) AS n ORDER BY k$Q$
        WHEN 'dir_out' THEN $Q$MATCH (p:CP86P)-[:CP86K]->(f) RETURN p.name AS k, count(f) AS n ORDER BY k$Q$
        WHEN 'dir_in' THEN $Q$MATCH (p:CP86P)<-[:CP86C]-(m) RETURN p.name AS k, count(m) AS n ORDER BY k$Q$
        WHEN 'dst_implied' THEN $Q$MATCH (m:CP86M)-[:CP86C]->(p:CP86P) RETURN m.id AS k, count(p) AS n ORDER BY k$Q$
        -- p4's only outgoing edge ends at 880201, a CP86Q node, which the label excludes, so p4 has no row
        WHEN 'dst_checked' THEN $Q$MATCH (p:CP86P)-[:CP86K]->(x:CP86P) RETURN p.name AS k, count(x) AS n ORDER BY k$Q$
        -- p1 has 2 distinct neighbours, {p1 (itself), p2}; p2 has 2, {p1, p3}
        WHEN 'distinct_node' THEN $Q$MATCH (p:CP86P)-[:CP86K]-(f) RETURN p, count(DISTINCT f) AS n ORDER BY p.name$Q$
        WHEN 'distinct_prop_rowpath' THEN $Q$MATCH (p:CP86P)-[:CP86K]-(f) RETURN p.grp AS k, count(DISTINCT f) AS n ORDER BY k$Q$
        -- p1 reaches p2 twice (the multi-edge), so p2's degree counts twice
        WHEN 'chained' THEN $Q$MATCH (a:CP86P {id: 880001})-[:CP86K]-(p) WITH p MATCH (p)-[:CP86K]-(f) RETURN p.id AS k, count(f) AS n ORDER BY k$Q$
        ELSE $Q$MATCH (p:CP86P)-[:CP86K]-(f) RETURN p.name AS k, count(f) AS n ORDER BY n DESC, k LIMIT 2$Q$ END;
      INSERT INTO cp86 SELECT qn, m, to_jsonb(array_agg(r ORDER BY r::text)) FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT q,
       (SELECT r FROM cp86 d WHERE d.q = x.q AND mode = 'store') =
       (SELECT r FROM cp86 d WHERE d.q = x.q AND mode = 'rows') AS same,
       (SELECT r FROM cp86 d WHERE d.q = x.q AND mode = 'store') AS store_rows
FROM (SELECT DISTINCT q FROM cp86) x ORDER BY q;
-- The store answers the degree count and records one hit; the
-- count(DISTINCT f) grouped by a property is counted from rows and records
-- none.
SELECT pdb_gai_stats_reset();
SELECT count(*) FROM pdb_cypher($Q$MATCH (p:CP86P)-[:CP86K]-(f) RETURN p.name AS k, count(f) AS n$Q$);
SELECT count(*) FROM pdb_cypher($Q$MATCH (p:CP86P)-[:CP86K]-(f) RETURN p.grp AS k, count(DISTINCT f) AS n$Q$);
SELECT pdb_count_store_hits() AS cp86_store_hits;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('CP86K','CP86C');
DELETE FROM pdb_nodes WHERE node_type IN ('CP86P','CP86M','CP86Q');
SELECT public.test_store_build() IS NOT NULL AS cp86_cleanup_rebuild;

-- ============================================================================
-- The node epoch and the label count.  A bare count of one label, whose
-- nodes all have that label as their node type, is answered from the
-- base's node-type array while `live = built` in pdb_store_node_epoch.
-- Every committing transaction that changes the node set (an INSERT, a
-- DELETE, a label UPDATE, a TRUNCATE) advances `live` once, and the store
-- count refuses until the next build; an UPDATE of properties only does
-- not advance it.
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_type = 'CP87P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 890000+g, 'CP87P', ARRAY['CP87P'], jsonb_build_object('id', 890000+g) FROM generate_series(1,7) g;
SELECT public.test_store_build() AS cp87_built;
SET plexaridb.expand_csr_topology = on;
SET plexaridb.count_store_paths = on;
-- The store answers the count (one hit), and the SQL path gives the same
-- value.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp87_served_hits;
SET plexaridb.count_store_paths = off;
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SET plexaridb.count_store_paths = on;
-- A three-row INSERT advances `live` exactly ONCE, not once per row.
SELECT live - built AS delta_before FROM pdb_store_node_epoch;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 890100+g, 'CP87P', ARRAY['CP87P'], '{}'::jsonb FROM generate_series(1,3) g;
SELECT live - built AS delta_after_one_stmt FROM pdb_store_node_epoch;
-- The epoch advances once per committing transaction: a second autocommit
-- statement is a second transaction and advances it again, while the
-- two-statement transaction below advances it once.  Each statement
-- changes the node set (an UPDATE that sets a label to its current value
-- would not).  Every CP87P node keeps CP87P as its node type, so the store
-- count can answer again after a build.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (890104, 'CP87P', ARRAY['CP87P'], '{}');
SELECT live - built AS delta_after_two_stmts FROM pdb_store_node_epoch;
BEGIN;
DELETE FROM pdb_nodes WHERE node_id = 890104;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (890104, 'CP87P', ARRAY['CP87P'], '{}');
SELECT live - built AS delta_inside_txn FROM pdb_store_node_epoch;
COMMIT;
SELECT live - built AS delta_after_txn FROM pdb_store_node_epoch;
-- The epoch has moved: the store count refuses and the SQL path answers 11.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp87_stale_hits;
-- A build brings the epoch level again, and the store answers.
SELECT public.test_store_build() IS NOT NULL AS cp87_rebuilt;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp87_fresh_again_hits;
-- An UPDATE of properties only does NOT advance the node epoch, so the
-- store still answers.  (Whether hot property values stay usable is a
-- separate check, not made here.)
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{x}', '1'::jsonb) WHERE node_id = 890001;
SELECT live = built AS still_fresh_after_prop_update FROM pdb_store_node_epoch;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp87_prop_update_hits;
-- Inside a transaction that wrote a node, the store count declines
-- whatever the epoch says: the epoch advances at the transaction's
-- commit, and the count must include the node it wrote.
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (890300, 'CP87P', ARRAY['CP87P'], '{}');
SELECT live = built AS fresh_inside_writing_txn FROM pdb_store_node_epoch;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp87_inside_txn_hits;
ROLLBACK;
-- An UPDATE of a node's LABELS advances the epoch, since the label counts
-- change.
UPDATE pdb_nodes SET node_labels = ARRAY['CP87P','Extra'] WHERE node_id = 890002;
SELECT live = built AS fresh_after_label_update FROM pdb_store_node_epoch;
-- Restoring the label and a DELETE advance it too; a build levels it for
-- the next check.
UPDATE pdb_nodes SET node_labels = ARRAY['CP87P'] WHERE node_id = 890002;
DELETE FROM pdb_nodes WHERE node_id = 890103;
SELECT public.test_store_build() IS NOT NULL AS cp87_rebuild2;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp87_after_delete_hits;
-- A build inside the transaction that wrote nodes takes in committed
-- writes only, so the two new nodes stay in the delta.  The build marks
-- the epoch stale, so the count is exact (12) and not the base's 10.
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 890200+g, 'CP87P', ARRAY['CP87P'], '{}'::jsonb FROM generate_series(1,2) g;
SELECT public.test_store_build() IS NOT NULL AS cp87_build_in_writing_txn;
COMMIT;
SELECT live = built AS fresh_after_build_in_writing_txn FROM pdb_store_node_epoch;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp87_build_in_txn_hits;
-- A build outside a writing transaction levels the epoch again, and the
-- store answers.
SELECT public.test_store_build() IS NOT NULL AS cp87_clean_build;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP87P) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp87_certified_hits;
-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type = 'CP87P';
SELECT public.test_store_build() IS NOT NULL AS cp87_cleanup_rebuild;

-- ============================================================================
-- Degree expressions: a COUNT {} or EXISTS {} subquery of one hop from the
-- bound node to an anonymous, unlabeled node is answered from the node's
-- runs, with the degree semantics of the section above (each edge once; a
-- self-loop once).  Anything richer runs its SQL once per row.
-- plexaridb.subq_degree_probe is read at execution time, not plan time,
-- so switching it on and off in one session compares the two paths
-- soundly.  The shapes are listed in a table, so a shape that returns no
-- rows still shows in the comparison.
--   Data: node 1 has in-degree 2 from two creators, node 2 has in-degree
--   2 through a MULTI-EDGE pair from one creator, and node 3 has only a
--   self-loop of another type.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W92C','W92L');
DELETE FROM pdb_nodes WHERE node_type IN ('W92P','W92M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (991001,'W92P',ARRAY['W92P'],'{"id":1}'),
 (991002,'W92P',ARRAY['W92P'],'{"id":2}'),
 (991003,'W92P',ARRAY['W92P'],'{"id":3}'),
 (991101,'W92M',ARRAY['W92M'],'{"id":11}'),
 (991102,'W92M',ARRAY['W92M'],'{"id":12}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (991201, 991101, 991001, 'W92C'), (991202, 991102, 991001, 'W92C'),
 (991203, 991101, 991002, 'W92C'), (991204, 991101, 991002, 'W92C'),
 (991205, 991003, 991003, 'W92L');
SELECT public.test_store_build() AS cp88_built;
CREATE TEMP TABLE cp88 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp88_shapes (nm text, q text);
INSERT INTO cp88_shapes VALUES
 ('cnt_in_typed',      'MATCH (p:W92P) RETURN p.id AS pid, COUNT { (p)<-[:W92C]-() } AS c ORDER BY pid'),
 ('cnt_out_typed',     'MATCH (p:W92P) RETURN p.id AS pid, COUNT { (p)-[:W92C]->() } AS c ORDER BY pid'),
 ('cnt_undir_untyped', 'MATCH (p:W92P) RETURN p.id AS pid, COUNT { (p)--() } AS c ORDER BY pid'),
 -- An undirected self-loop is ONE relationship and matches once.
 ('cnt_selfloop',      'MATCH (p:W92P {id: 3}) RETURN COUNT { (p)-[:W92L]-() } AS c'),
 ('ex_in',             'MATCH (p:W92P) RETURN p.id AS pid, EXISTS { (p)<-[:W92C]-() } AS e ORDER BY pid'),
 -- An edge type the store has never seen counts zero (EXISTS: false).
 ('cnt_unknown_type',  'MATCH (p:W92P {id: 1}) RETURN COUNT { (p)<-[:NOPE]-() } AS c'),
 -- These richer shapes decline and run as SQL; their values must still match.
 ('dec_label_free',    'MATCH (p:W92P {id: 1}) RETURN COUNT { (p)<-[:W92C]-(:W92M) } AS c'),
 ('dec_where',         'MATCH (p:W92P {id: 1}) RETURN COUNT { (p)<-[:W92C]-(m) WHERE m.id = 11 } AS c'),
 ('dec_varlen',        'MATCH (p:W92P {id: 1}) RETURN COUNT { (p)<-[:W92C*1..1]-() } AS c'),
 -- With both endpoints bound, COUNT runs as SQL (an EXISTS would check for an edge between the two nodes instead).
 ('dec_pair_bound',    'MATCH (a:W92M {id: 11}) MATCH (p:W92P {id: 2}) RETURN COUNT { (a)-[:W92C]->(p) } AS c');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp88_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.subq_degree_probe = on;
      ELSE SET plexaridb.subq_degree_probe = off; END IF;
      INSERT INTO cp88 SELECT nm, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.subq_degree_probe = on;
SELECT nm,
       (SELECT count(*) FROM cp88 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp88 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp88 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp88 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM cp88 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT r FROM cp88 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp88_shapes x ORDER BY nm;
-- Print the values, for the reader.
SELECT r FROM cp88 WHERE nm = 'cnt_in_typed' AND mode = 'on' ORDER BY r::text;
SELECT r FROM cp88 WHERE nm = 'cnt_undir_untyped' AND mode = 'on' ORDER BY r::text;
SELECT r FROM cp88 WHERE nm = 'cnt_selfloop' AND mode = 'on';
SELECT r FROM cp88 WHERE nm = 'dec_pair_bound' AND mode = 'on';
-- The probe counter is read after each query: the typed shape records
-- three hits (one per W92P node), the untyped shape three more.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp88_rows1 FROM pdb_cypher($Q$MATCH (p:W92P) RETURN p.id AS pid, COUNT { (p)<-[:W92C]-() } AS c$Q$) r;
SELECT pdb_subq_csr_probe_hits() AS cp88_hits_after_q1;
SELECT count(*) AS cp88_rows2 FROM pdb_cypher($Q$MATCH (p:W92P) RETURN p.id AS pid, COUNT { (p)--() } AS c$Q$) r;
SELECT pdb_subq_csr_probe_hits() AS cp88_hits_after_q2;
-- An edge written after the build makes its endpoint a touched node, which
-- the probe reads through the view: the count SEES the new edge, and the
-- probe still records its hit.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (991206, 991102, 991003, 'W92C');
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (p:W92P {id: 3}) RETURN COUNT { (p)<-[:W92C]-() } AS c') AS cp88_stale_value;
SELECT pdb_subq_csr_probe_hits() AS cp88_stale_hits;
-- Cleanup (scoped; edges before nodes)
DROP TABLE cp88, cp88_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W92C','W92L');
DELETE FROM pdb_nodes WHERE node_type IN ('W92P','W92M');
SELECT public.test_store_build() IS NOT NULL AS cp88_cleanup_rebuild;

-- ============================================================================
-- Grouped counts over a scan: an Aggregate over a bare labeled scan,
-- grouped by properties, becomes ONE SQL GROUP BY.  Group keys compare as
-- jsonb values: the number 1 and the string "1" are different groups,
-- and a JSON null property merges with a missing key into the null group
-- (the generated SQL applies NULLIF).  plexaridb.count_store_paths
-- switches this and the other count fast paths off for the comparison.
--   Data: g='a' x2, g='b' x1, g=1 (number) x1, g="1" (string) x1,
--   g=true x1, g=JSON null x1, g missing x1; h is set on some rows for
--   two-key grouping and the filter cases.
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_type = 'W93G';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (989001,'W93G',ARRAY['W93G'],'{"g":"a","h":1,"id":989001}'),
 (989002,'W93G',ARRAY['W93G'],'{"g":"a","h":2,"id":989002}'),
 (989003,'W93G',ARRAY['W93G'],'{"g":"b","h":1,"id":989003}'),
 (989004,'W93G',ARRAY['W93G'],'{"g":1,"id":989004}'),
 (989005,'W93G',ARRAY['W93G'],'{"g":"1","id":989005}'),
 (989006,'W93G',ARRAY['W93G'],'{"g":true,"id":989006}'),
 (989007,'W93G',ARRAY['W93G'],'{"g":null,"id":989007}'),
 (989008,'W93G',ARRAY['W93G'],'{"id":989008}'),
 -- 1.0 groups WITH the number 1 (jsonb compares numbers by value) and
 -- stays separate from the string "1", in BOTH paths.
 (989009,'W93G',ARRAY['W93G'],'{"g":1.0,"id":989009}');
CREATE TEMP TABLE cp89 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp89_shapes (nm text, q text);
INSERT INTO cp89_shapes VALUES
 -- Groups by jsonb value: "a":2, "b":1, 1:2 (1 and 1.0), "1":1, true:1,
 -- null:2 (JSON null and the missing key merged).
 ('one_key',   'MATCH (p:W93G) RETURN p.g AS g, count(*) AS n ORDER BY n DESC, toString(g)'),
 ('count_var', 'MATCH (p:W93G) RETURN p.g AS g, count(p) AS n ORDER BY n DESC, toString(g)'),
 ('two_keys',  'MATCH (p:W93G) RETURN p.g AS g, p.h AS h, count(*) AS n ORDER BY n DESC, toString(g), toString(h)'),
 -- WHERE and inline-property filters still apply under grouping.
 ('with_where','MATCH (p:W93G) WHERE p.h = 1 RETURN p.g AS g, count(*) AS n ORDER BY toString(g)'),
 ('with_inline','MATCH (p:W93G {h: 1}) RETURN p.g AS g, count(*) AS n ORDER BY toString(g)'),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_sum',   'MATCH (p:W93G) RETURN p.g AS g, sum(p.h) AS s ORDER BY toString(g)'),
 ('dec_residual','MATCH (p:W93G) WHERE p.g = p.h RETURN p.g AS g, count(*) AS n ORDER BY toString(g)');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp89_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp89 SELECT nm, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp89 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp89 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp89 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp89 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM cp89 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT r FROM cp89 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp89_shapes x ORDER BY nm;
-- The values show the groups kept apart by type and the merged null group.
SELECT r FROM cp89 WHERE nm = 'one_key' AND mode = 'on' ORDER BY r::text COLLATE "C";
SELECT r FROM cp89 WHERE nm = 'two_keys' AND mode = 'on' ORDER BY r::text COLLATE "C";
SELECT r FROM cp89 WHERE nm = 'with_where' AND mode = 'on' ORDER BY r::text;
-- The grouped scan records one hit in pdb_count_store_hits(); the sum()
-- shape declines and records none.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp89_rows FROM pdb_cypher($Q$MATCH (p:W93G) RETURN p.g AS g, count(*) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp89_grouped_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp89_sum_rows FROM pdb_cypher($Q$MATCH (p:W93G) RETURN p.g AS g, sum(p.h) AS s$Q$) r;
SELECT pdb_count_store_hits() AS cp89_decline_hits;
-- Cleanup (scoped)
DROP TABLE cp89, cp89_shapes;
DELETE FROM pdb_nodes WHERE node_type = 'W93G';

-- ============================================================================
-- ORDER BY and LIMIT over grouped counts over a scan.  The count fast
-- path answers these spellings and reproduces the general executor's
-- sort order (containers < string < boolean < number < null; strings in
-- C collation; false < true).  The comparison here is ORDER-SENSITIVE:
-- rows carry their output position (row_number over the set-returning
-- function), so on and off must agree on the SEQUENCE, not just the set.
--   Data: g in {'a','a','b', 5, false, JSON null, missing}.
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_type = 'W94O';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (986001,'W94O',ARRAY['W94O'],'{"g":"a","id":986001}'),
 (986002,'W94O',ARRAY['W94O'],'{"g":"a","id":986002}'),
 (986003,'W94O',ARRAY['W94O'],'{"g":"b","id":986003}'),
 (986004,'W94O',ARRAY['W94O'],'{"g":5,"id":986004}'),
 (986005,'W94O',ARRAY['W94O'],'{"g":false,"id":986005}'),
 (986006,'W94O',ARRAY['W94O'],'{"g":null,"id":986006}'),
 (986007,'W94O',ARRAY['W94O'],'{"id":986007}');
CREATE TEMP TABLE cp90 (nm text, mode text, ord bigint, r jsonb);
CREATE TEMP TABLE cp90_shapes (nm text, q text);
INSERT INTO cp90_shapes VALUES
 -- Ordered by the count, with the key breaking ties.
 ('ord_cnt_desc', 'MATCH (p:W94O) RETURN p.g AS g, count(*) AS n ORDER BY n DESC, g'),
 -- Ascending over mixed types: strings < boolean < number < null (the null group has 2).
 ('ord_key_asc',  'MATCH (p:W94O) RETURN p.g AS g, count(*) AS n ORDER BY g'),
 -- Descending puts the null group first.
 ('ord_key_desc', 'MATCH (p:W94O) RETURN p.g AS g, count(*) AS n ORDER BY g DESC'),
 ('ord_limit',    'MATCH (p:W94O) RETURN p.g AS g, count(*) AS n ORDER BY n DESC, g LIMIT 2'),
 -- The spelling of openCypher TCK scenario WithOrderBy2 [22], which the count fast path answers.
 ('w22_shape',    'MATCH (p:W94O) WITH p.g AS g, count(*) AS cnt ORDER BY p.g DESC LIMIT 1 RETURN g, cnt');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp90_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp90
        SELECT nm, m, row_number() OVER (), r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp90 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp90 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT ord, r FROM cp90 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT ord, r FROM cp90 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT ord, r FROM cp90 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT ord, r FROM cp90 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp90_shapes x ORDER BY nm;
-- Print the sequences, for the reader.
SELECT ord, r FROM cp90 WHERE nm = 'ord_key_asc' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp90 WHERE nm = 'ord_key_desc' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp90 WHERE nm = 'ord_limit' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp90 WHERE nm = 'w22_shape' AND mode = 'on' ORDER BY ord;
-- This spelling records one hit in pdb_count_store_hits().
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp90_rows FROM pdb_cypher($Q$MATCH (p:W94O) RETURN p.g AS g, count(*) AS n ORDER BY n DESC, g$Q$) r;
SELECT pdb_count_store_hits() AS cp90_hinted_hits;
-- Cleanup (scoped)
DROP TABLE cp90, cp90_shapes;
DELETE FROM pdb_nodes WHERE node_type = 'W94O';

-- ============================================================================
-- Degree counts grouped by a property key over a whole label.  Tier A:
-- when the key is a registered hot property, the store groups the
-- degrees in C, with no SQL; the nodes whose value is not an integer (a
-- string, JSON null or a missing key) are looked up as tier B looks up
-- every node, in one batched `= ANY` fetch.  Tier B: a key that is not
-- registered is fetched that way for every node.  The test holds the
-- semantics: the degrees of nodes sharing a key value ADD UP, JSON null
-- and a missing key share one null group, and a top-k is compared in
-- order through row_number, as above.
--   Data: grp 7 on two nodes (degrees 2 and 1), "x" (1), JSON null (1),
--   missing (1); a node with degree 0 produces no row.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W95E';
DELETE FROM pdb_nodes WHERE node_type IN ('W95D','W95M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (985001,'W95D',ARRAY['W95D'],'{"grp":7,"id":985001}'),
 (985002,'W95D',ARRAY['W95D'],'{"grp":7,"id":985002}'),
 (985003,'W95D',ARRAY['W95D'],'{"grp":"x","id":985003}'),
 (985004,'W95D',ARRAY['W95D'],'{"grp":null,"id":985004}'),
 (985005,'W95D',ARRAY['W95D'],'{"id":985005}'),
 (985006,'W95D',ARRAY['W95D'],'{"grp":9,"id":985006}'),
 (985101,'W95M',ARRAY['W95M'],'{"id":985101}'),
 (985102,'W95M',ARRAY['W95M'],'{"id":985102}'),
 (985103,'W95M',ARRAY['W95M'],'{"id":985103}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (985201, 985101, 985001, 'W95E'), (985202, 985102, 985001, 'W95E'),
 (985203, 985103, 985002, 'W95E'),
 (985204, 985101, 985003, 'W95E'),
 (985205, 985102, 985004, 'W95E'),
 (985206, 985103, 985005, 'W95E');
SELECT public.test_store_build() AS cp91_built;
CREATE TEMP TABLE cp91 (nm text, mode text, ord bigint, r jsonb);
CREATE TEMP TABLE cp91_shapes (nm text, q text);
INSERT INTO cp91_shapes VALUES
 -- Duplicate values add up (7 -> 3), "x" -> 1, and JSON null and missing
 -- merge (null -> 2); grp 9 has degree 0 and produces no row.
 ('propkey', 'MATCH (d:W95D)<-[:W95E]-(m) RETURN d.grp AS g, count(m) AS n ORDER BY n DESC, toString(g)'),
 ('propkey_topk', 'MATCH (d:W95D)<-[:W95E]-(m) RETURN d.grp AS g, count(m) AS n ORDER BY n DESC, toString(g) LIMIT 2'),
 ('nodekey_regression', 'MATCH (d:W95D)<-[:W95E]-(m) RETURN d.id AS k, count(m) AS n ORDER BY n DESC, k LIMIT 3');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp91_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp91
        SELECT nm, m, row_number() OVER (), r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
-- Tier B answers while grp is not registered; the comparison is ordered.
SELECT nm,
       (SELECT count(*) FROM cp91 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp91 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT ord, r FROM cp91 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT ord, r FROM cp91 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT ord, r FROM cp91 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT ord, r FROM cp91 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp91_shapes x ORDER BY nm;
SELECT ord, r FROM cp91 WHERE nm = 'propkey' AND mode = 'on' ORDER BY ord;
-- Tier B records one hit.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp91_b_rows FROM pdb_cypher($Q$MATCH (d:W95D)<-[:W95E]-(m) RETURN d.grp AS g, count(m) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp91_tierB_hits;
-- Registering grp as a hot property and building brings in tier A: the
-- values stay the same, and the query records one MORE hit (two).
SELECT pdb_store_register_hot_property('grp','W95D');
SELECT public.test_store_build() AS cp91_rebuilt;
DELETE FROM cp91 WHERE nm = 'propkey';
DO $D$
DECLARE m text;
BEGIN
  FOREACH m IN ARRAY ARRAY['on','off'] LOOP
    IF m = 'on' THEN SET plexaridb.count_store_paths = on;
    ELSE SET plexaridb.count_store_paths = off; END IF;
    INSERT INTO cp91
      SELECT 'propkey', m, row_number() OVER (), r
      FROM pdb_cypher('MATCH (d:W95D)<-[:W95E]-(m) RETURN d.grp AS g, count(m) AS n ORDER BY n DESC, toString(g)') AS r;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT 'tierA_same' AS chk,
       (SELECT count(*) FROM (SELECT ord, r FROM cp91 o WHERE o.nm = 'propkey' AND mode = 'on' EXCEPT ALL SELECT ord, r FROM cp91 f WHERE f.nm = 'propkey' AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT ord, r FROM cp91 f WHERE f.nm = 'propkey' AND mode = 'off' EXCEPT ALL SELECT ord, r FROM cp91 o WHERE o.nm = 'propkey' AND mode = 'on') d) AS only_off;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp91_a_rows FROM pdb_cypher($Q$MATCH (d:W95D)<-[:W95E]-(m) RETURN d.grp AS g, count(m) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp91_tierA_hits;
-- An UPDATE of the hot property without a build stops tier A, since the
-- property has changed since the build.  The write is a delta entry but
-- does not change the node set: the node epoch stays level, so tier B
-- still answers (one hit), reading the new value through SQL.
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{grp}', '8'::jsonb)
 WHERE node_id = 985002;
SELECT pdb_gai_stats_reset();
-- (The SQL ORDER BY settles ties between equal counts.  The Cypher tie
-- key, an expression over an alias after an aggregation, does not order
-- the rows, a known gap in sort planning, so their order would depend on
-- the path that answered.)
SELECT r FROM pdb_cypher($Q$MATCH (d:W95D)<-[:W95E]-(m) RETURN d.grp AS g, count(m) AS n ORDER BY n DESC, toString(g)$Q$) r ORDER BY (r->>'n')::int DESC, r->>'g';
SELECT pdb_count_store_hits() AS cp91_prop_update_hits;
SET plexaridb.count_store_paths = off;
SELECT r FROM pdb_cypher($Q$MATCH (d:W95D)<-[:W95E]-(m) RETURN d.grp AS g, count(m) AS n ORDER BY n DESC, toString(g)$Q$) r ORDER BY (r->>'n')::int DESC, r->>'g';
SET plexaridb.count_store_paths = on;
-- A label UPDATE changes the node set: the node epoch moves and tier B
-- stops too (no hit); the SQL path still gives exact values.
UPDATE pdb_nodes SET node_labels = ARRAY['W95D', 'W95Extra'] WHERE node_id = 985003;
SELECT pdb_gai_stats_reset();
SELECT r FROM pdb_cypher($Q$MATCH (d:W95D)<-[:W95E]-(m) RETURN d.grp AS g, count(m) AS n ORDER BY n DESC, toString(g)$Q$) r ORDER BY (r->>'n')::int DESC, r->>'g';
SELECT pdb_count_store_hits() AS cp91_stale_hits;
-- Cleanup (scoped; hot registration too)
DROP TABLE cp91, cp91_shapes;
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W95D';
DELETE FROM pdb_edges WHERE edge_type = 'W95E';
DELETE FROM pdb_nodes WHERE node_type IN ('W95D','W95M');
SELECT public.test_store_build() IS NOT NULL AS cp91_cleanup_rebuild;

-- ============================================================================
-- The grouped meet: an anchored two-hop count of shared neighbours,
-- (p {id: 1})-->(t)<--(o) RETURN o.id, count(t), is aggregated during the
-- walk over the CSR, counting pairs in a hash keyed by node, and its keys
-- and output go through the grouping tiers of the section above.  The
-- pushed-down `key <> literal` filter compares the key's canonical text
-- (a literal the executor turned into a parameter resolves the same way).
-- The rows are compared in order.
-- RELATIONSHIP UNIQUENESS: the pattern's two relationships are distinct
-- edges, so the anchor reaches itself ONLY through multi-edges.  p1 has
-- TWO edges to tag 103, which gives the anchor c=2 in the unfiltered
-- spelling (each ordered pair of its two distinct edges to 103), while a
-- tag joined to p1 by one edge adds nothing to it.
--   Data: p1 tags 101, 102, 103 and 103 again; p2 shares 101 and 102
--   (c=2); p3 has two edges to 103, meeting p1's two, so c=4.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W96I';
DELETE FROM pdb_nodes WHERE node_type IN ('W96P','W96T');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (984001,'W96P',ARRAY['W96P'],'{"id":1,"h":9}'),
 (984002,'W96P',ARRAY['W96P'],'{"id":2,"h":9}'),
 (984003,'W96P',ARRAY['W96P'],'{"id":3,"h":8}'),
 (984101,'W96T',ARRAY['W96T'],'{"id":101}'),
 (984102,'W96T',ARRAY['W96T'],'{"id":102}'),
 (984103,'W96T',ARRAY['W96T'],'{"id":103}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (984201, 984001, 984101, 'W96I'), (984202, 984001, 984102, 'W96I'),
 (984203, 984001, 984103, 'W96I'), (984208, 984001, 984103, 'W96I'),
 (984204, 984002, 984101, 'W96I'), (984205, 984002, 984102, 'W96I'),
 (984206, 984003, 984103, 'W96I'), (984207, 984003, 984103, 'W96I');
SELECT public.test_store_build() AS cp92_built;
CREATE TEMP TABLE cp92 (nm text, mode text, ord bigint, r jsonb);
CREATE TEMP TABLE cp92_shapes (nm text, q text);
INSERT INTO cp92_shapes VALUES
 ('meet',        'MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c ORDER BY c DESC, id'),
 ('meet_nofilter','MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) RETURN o.id AS id, count(t) AS c ORDER BY c DESC, id'),
 ('meet_limit',  'MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c ORDER BY c DESC, id LIMIT 1'),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_distinct','MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(DISTINCT t) AS c ORDER BY c DESC, id'),
 ('dec_nonkey_filter','MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.h <> 9 RETURN o.id AS id, count(t) AS c ORDER BY c DESC, id'),
 ('dec_unanchored','MATCH (p:W96P)-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c ORDER BY c DESC, id'),
 ('dec_varlen',  'MATCH (p:W96P {id: 1})-[:W96I*1..1]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c ORDER BY c DESC, id');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp92_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp92
        SELECT nm, m, row_number() OVER (), r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp92 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp92 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT ord, r FROM cp92 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT ord, r FROM cp92 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT ord, r FROM cp92 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT ord, r FROM cp92 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp92_shapes x ORDER BY nm;
-- Print the sequences, for the reader.
SELECT ord, r FROM cp92 WHERE nm = 'meet' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp92 WHERE nm = 'meet_nofilter' AND mode = 'on' ORDER BY ord;
-- With the key not registered, the meet records one hit; with W96P.id
-- registered as a hot property, tier A resolves the keys and the query
-- records two hits.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp92_rows FROM pdb_cypher($Q$MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c$Q$) r;
SELECT pdb_count_store_hits() AS cp92_meet_hits;
SELECT pdb_store_register_hot_property('id','W96P');
SELECT public.test_store_build() AS cp92_rebuilt;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp92_rows_a FROM pdb_cypher($Q$MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c$Q$) r;
SELECT pdb_count_store_hits() AS cp92_meet_tierA_hits;
-- A node written away from the walk makes the node epoch stale, but the
-- meet still answers (two hits).  Relabelling a tag on the walk makes it
-- decline (no hit), and the rows match those with the fast path off.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (996099, 'W96P', ARRAY['W96P'], '{"id": 99}');
SELECT live = built AS w214_cp92_epoch_fresh FROM pdb_store_node_epoch;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS w214_cp92_rows FROM pdb_cypher($Q$MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c$Q$) r;
SELECT pdb_count_store_hits() AS w214_cp92_stale_write_hits;
UPDATE pdb_nodes SET node_type = 'W96X', node_labels = ARRAY['W96X'] WHERE node_id = (SELECT min(node_id) FROM pdb_nodes WHERE node_type = 'W96T');
SELECT pdb_gai_stats_reset();
SELECT count(*) AS w214_cp92_relabel_rows FROM pdb_cypher($Q$MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c$Q$) r;
SELECT pdb_count_store_hits() AS w214_cp92_relabel_hits;
SET plexaridb.count_store_paths = off;
SELECT count(*) AS w214_cp92_relabel_rows_off FROM pdb_cypher($Q$MATCH (p:W96P {id: 1})-[:W96I]->(t:W96T)<-[:W96I]-(o:W96P) WHERE o.id <> 1 RETURN o.id AS id, count(t) AS c$Q$) r;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped; hot registration too)
DROP TABLE cp92, cp92_shapes;
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W96P';
DELETE FROM pdb_edges WHERE edge_type = 'W96I';
DELETE FROM pdb_nodes WHERE node_type IN ('W96P','W96T','W96X');
SELECT public.test_store_build() IS NOT NULL AS cp92_cleanup_rebuild;

-- ============================================================================
-- Two-hop pair counts as a sum of neighbour degrees: one walk over the
-- anchor's run plus a degree read per neighbour, with relationship
-- uniqueness (the count subtracts the arriving edge when that edge also
-- matches hop 2) and the self-loop rule at hop 1 (an undirected self-loop
-- is one relationship, matched once).
--   Data: anchor 1 -A- hub 2 (B edges to 4, 5, 6 and a B self-loop), a
--   MULTI A-edge pair to 3 (with one B edge to 7), an A self-loop at the
--   anchor, and a second A edge 2->1.  Counted by hand: untyped 18,
--   A then B 10, A then A 8, directed A then B 6.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W97A','W97B');
DELETE FROM pdb_nodes WHERE node_type = 'W97N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 983000+g, 'W97N', ARRAY['W97N'], jsonb_build_object('id', g)
FROM generate_series(1,8) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (983101, 983001, 983002, 'W97A'),
 (983102, 983001, 983003, 'W97A'), (983103, 983001, 983003, 'W97A'),
 (983104, 983001, 983001, 'W97A'),
 (983201, 983002, 983004, 'W97B'), (983202, 983002, 983005, 'W97B'),
 (983203, 983002, 983006, 'W97B'), (983204, 983002, 983002, 'W97B'),
 (983205, 983003, 983007, 'W97B'),
 (983206, 983002, 983001, 'W97A');
SELECT public.test_store_build() AS cp93_built;
CREATE TEMP TABLE cp93 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp93_shapes (nm text, q text);
-- Every shape is compared on and off.  Without the fast path the
-- executor enumerates the paths and checks relationship uniqueness on
-- every branch of Expand that emits a row, so the subtracting count must
-- agree with that enumeration (a branch that skipped the check would
-- count a reused edge).
INSERT INTO cp93_shapes VALUES
 ('untyped',  'MATCH (m:W97N {id: 1})--(x)--(y) RETURN count(*) AS n'),
 ('typed_ab', 'MATCH (m:W97N {id: 1})-[:W97A]-(x)-[:W97B]-(y) RETURN count(*) AS n'),
 ('typed_aa', 'MATCH (m:W97N {id: 1})-[:W97A]-(x)-[:W97A]-(y) RETURN count(*) AS n'),
 ('directed', 'MATCH (m:W97N {id: 1})-[:W97A]->(x)-[:W97B]->(y) RETURN count(*) AS n'),
 ('count_y',  'MATCH (m:W97N {id: 1})--(x)--(y) RETURN count(y) AS n'),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_label',    'MATCH (m:W97N {id: 1})--(x:W97N)--(y) RETURN count(*) AS n'),
 ('dec_distinct', 'MATCH (m:W97N {id: 1})--(x)--(y) RETURN count(DISTINCT y) AS n'),
 ('dec_grouped',  'MATCH (m:W97N {id: 1})--(x)--(y) RETURN x.id AS xid, count(*) AS n ORDER BY xid'),
 ('dec_unanchored','MATCH (m:W97N)--(x)--(y) RETURN count(*) AS n');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp93_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp93 SELECT nm, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp93 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp93 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp93 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp93 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM cp93 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT r FROM cp93 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp93_shapes x ORDER BY nm;
-- Print the values: untyped 18, A then A 8, A then B 10, directed 6, as
-- counted by hand above.
SELECT r FROM cp93 WHERE nm = 'untyped' AND mode = 'on';
SELECT r FROM cp93 WHERE nm = 'typed_aa' AND mode = 'on';
SELECT r FROM cp93 WHERE nm = 'typed_ab' AND mode = 'on';
SELECT r FROM cp93 WHERE nm = 'directed' AND mode = 'on';
-- The degree sum answers (one hit); a label on the middle node makes it
-- decline (no hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp93_rows FROM pdb_cypher($Q$MATCH (m:W97N {id: 1})--(x)--(y) RETURN count(*) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp93_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp93_dec_rows FROM pdb_cypher($Q$MATCH (m:W97N {id: 1})--(x:W97N)--(y) RETURN count(*) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp93_dec_hits;
-- Cleanup (scoped)
DROP TABLE cp93, cp93_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W97A','W97B');
DELETE FROM pdb_nodes WHERE node_type = 'W97N';
SELECT public.test_store_build() IS NOT NULL AS cp93_cleanup_rebuild;

-- ============================================================================
-- Fixed-length trail counts (-[*k..k]-) as a degree sum over the trails
-- one hop shorter: the last hop is a degree read, never a walk.  This
-- extends the previous section's subtraction of the arriving edge to the
-- whole trail before it: at the last node y, the count subtracts each
-- earlier trail edge that is incident to y and matches the hop's
-- direction there (the direction flips across an edge; a self-loop
-- matches both ways).
--   Data: anchor 1 with an A self-loop and a MULTI A pair to 7; a
--   triangle 1-2-3-1 (an earlier edge is incident to the last node); a
--   second, reverse edge 2->1; node 2 fans out to 4, 5 and 6; a
--   self-loop at 3, in the middle; and a B chain 1-8-9 plus 3-8, which
--   checks that edge types stay apart.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W99A','W99B');
DELETE FROM pdb_nodes WHERE node_type = 'W99N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 981000+g, 'W99N', ARRAY['W99N'], jsonb_build_object('id', g)
FROM generate_series(1,9) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (981101, 981001, 981002, 'W99A'),
 (981102, 981002, 981003, 'W99A'), (981103, 981003, 981001, 'W99A'),
 (981104, 981002, 981001, 'W99A'),
 (981105, 981001, 981007, 'W99A'), (981106, 981001, 981007, 'W99A'),
 (981107, 981001, 981001, 'W99A'),
 (981108, 981003, 981003, 'W99A'),
 (981109, 981002, 981004, 'W99A'), (981110, 981002, 981005, 'W99A'),
 (981111, 981002, 981006, 'W99A'),
 (981201, 981001, 981008, 'W99B'), (981202, 981008, 981009, 'W99B'),
 (981203, 981003, 981008, 'W99B');
SELECT public.test_store_build() AS cp94_built;
CREATE TEMP TABLE cp94 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp94_shapes (nm text, q text);
INSERT INTO cp94_shapes VALUES
 ('u2',      'MATCH (m:W99N {id: 1})-[*2..2]-(f) RETURN count(f) AS n'),
 ('u3',      'MATCH (m:W99N {id: 1})-[*3..3]-(f) RETURN count(f) AS n'),
 ('t2',      'MATCH (m:W99N {id: 1})-[:W99A*2..2]-(f) RETURN count(f) AS n'),
 ('t3',      'MATCH (m:W99N {id: 1})-[:W99A*3..3]-(f) RETURN count(f) AS n'),
 ('b3',      'MATCH (m:W99N {id: 1})-[:W99B*3..3]-(f) RETURN count(f) AS n'),
 ('d2out',   'MATCH (m:W99N {id: 1})-[:W99A*2..2]->(f) RETURN count(f) AS n'),
 ('d3out',   'MATCH (m:W99N {id: 1})-[:W99A*3..3]->(f) RETURN count(f) AS n'),
 ('d3in',    'MATCH (m:W99N {id: 1})<-[:W99A*3..3]-(f) RETURN count(f) AS n'),
 ('star3',   'MATCH (m:W99N {id: 1})-[*3..3]-(f) RETURN count(*) AS n'),
 ('edge3',   'MATCH (m:W99N {id: 1})-[r:W99A*3..3]-(f) RETURN count(r) AS n'),
 ('dead3',   'MATCH (m:W99N {id: 1})-[:W99ZZZ*3..3]-(f) RETURN count(f) AS n'),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_13',  'MATCH (m:W99N {id: 1})-[:W99A*1..3]-(f) RETURN count(f) AS n'),
 ('dec_44',  'MATCH (m:W99N {id: 1})-[:W99A*4..4]-(f) RETURN count(f) AS n'),
 ('dec_distinct', 'MATCH (m:W99N {id: 1})-[*3..3]-(f) RETURN count(DISTINCT f) AS n'),
 ('dec_label',    'MATCH (m:W99N {id: 1})-[*3..3]-(f:W99N) RETURN count(f) AS n'),
 ('dec_path',     'MATCH p = (m:W99N {id: 1})-[*3..3]-(f) RETURN count(f) AS n'),
 ('dec_unanchored','MATCH (m:W99N)-[:W99A*3..3]-(f) RETURN count(f) AS n');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp94_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp94 SELECT nm, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp94 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp94 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp94 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp94 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM cp94 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT r FROM cp94 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp94_shapes x ORDER BY nm;
-- Print the values, for the reader.
SELECT r FROM cp94 WHERE nm = 'u2' AND mode = 'on';
SELECT r FROM cp94 WHERE nm = 'u3' AND mode = 'on';
SELECT r FROM cp94 WHERE nm = 't3' AND mode = 'on';
SELECT r FROM cp94 WHERE nm = 'd3out' AND mode = 'on';
SELECT r FROM cp94 WHERE nm = 'dead3' AND mode = 'on';
-- The *3..3 count answers (one hit); *4..4 declines (no hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp94_rows FROM pdb_cypher($Q$MATCH (m:W99N {id: 1})-[*3..3]-(f) RETURN count(f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp94_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp94_dec_rows FROM pdb_cypher($Q$MATCH (m:W99N {id: 1})-[:W99A*4..4]-(f) RETURN count(f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp94_dec_hits;
-- Cleanup (scoped)
DROP TABLE cp94, cp94_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W99A','W99B');
DELETE FROM pdb_nodes WHERE node_type = 'W99N';
SELECT public.test_store_build() IS NOT NULL AS cp94_cleanup_rebuild;

-- ============================================================================
-- Distinct reachable nodes under a relationship predicate: count(DISTINCT
-- f) with WHERE ALL(x IN r WHERE pred) walks only the edges that satisfy
-- pred instead of enumerating trails.  The walk's evaluation of pred must
-- keep Cypher's three-valued logic: a number compared with a string is
-- NULL (excluded), NOT(NULL) stays NULL, equality across types is FALSE,
-- and 5 = 5.0.
--   Data (W102K, read in BOTH directions): a(1)-2{w:5}, 2-3{w:5.0},
--   a-4{w:1}, 4-5{w:5} (5 is reachable only past the failing edge),
--   2-6{w:"5"} (a string under numeric comparison), a-7 twice, {w:5} and
--   {w:4} (two parallel edges), a-8 (no w), a-11{w:"zzz"}.
--   W102L, directed: a->9{w:5}, 9->10{w:5}, 10->a{w:5}.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W102K','W102L');
DELETE FROM pdb_nodes WHERE node_type = 'W102P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 977000+g, 'W102P', ARRAY['W102P'], jsonb_build_object('id', g)
FROM generate_series(1,11) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (977101, 977001, 977002, 'W102K', '{"w": 5}'),
 (977102, 977002, 977003, 'W102K', '{"w": 5.0}'),
 (977103, 977001, 977004, 'W102K', '{"w": 1}'),
 (977104, 977004, 977005, 'W102K', '{"w": 5}'),
 (977105, 977002, 977006, 'W102K', '{"w": "5"}'),
 (977106, 977001, 977007, 'W102K', '{"w": 5}'),
 (977107, 977001, 977007, 'W102K', '{"w": 4}'),
 (977108, 977001, 977008, 'W102K', '{}'),
 (977109, 977001, 977011, 'W102K', '{"w": "zzz"}'),
 (977201, 977001, 977009, 'W102L', '{"w": 5}'),
 (977202, 977009, 977010, 'W102L', '{"w": 5}'),
 (977203, 977010, 977001, 'W102L', '{"w": 5}');
SELECT public.test_store_build() AS cp95_built;
CREATE TEMP TABLE cp95 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp95_shapes (nm text, q text);
INSERT INTO cp95_shapes VALUES
 ('gt_num',   'MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('gt_num11', 'MATCH (m:W102P {id: 1})-[r:W102K*1..1]-(f) WHERE ALL(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('eq_halfint','MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w = 5) RETURN count(DISTINCT f) AS n'),
 ('min0',     'MATCH (m:W102P {id: 1})-[r:W102K*0..2]-(f) WHERE ALL(x IN r WHERE x.w = 1) RETURN count(DISTINCT f) AS n'),
 ('str_gt',   'MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w > ''2010'') RETURN count(DISTINCT f) AS n'),
 ('not_lt',   'MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE NOT (x.w < 4)) RETURN count(DISTINCT f) AS n'),
 ('is_not_null','MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w IS NOT NULL) RETURN count(DISTINCT f) AS n'),
 ('and_range','MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w > 3 AND x.w < 10) RETURN count(DISTINCT f) AS n'),
 ('or_form',  'MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w = 1 OR x.w = 4) RETURN count(DISTINCT f) AS n'),
 ('dir_out',  'MATCH (m:W102P {id: 1})-[r:W102L*1..2]->(f) WHERE ALL(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('dir_in',   'MATCH (m:W102P {id: 1})<-[r:W102L*1..2]-(f) WHERE ALL(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('untyped',  'MATCH (m:W102P {id: 1})-[r*1..2]-(f) WHERE ALL(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_13',   'MATCH (m:W102P {id: 1})-[r:W102K*1..3]-(f) WHERE ALL(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('dec_nondist','MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w > 3) RETURN count(f) AS n'),
 ('dec_arith','MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w + 1 > 4) RETURN count(DISTINCT f) AS n'),
 ('dec_outer','MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w > m.id) RETURN count(DISTINCT f) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp95_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp95 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp95 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp95 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp95 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp95 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp95_shapes x ORDER BY nm;
-- The walk answers (one hit).  A bare property is not a predicate: the
-- walk declines it (no hit), and the numbers and strings under x.w raise
-- the type error, with the walk on or off.  (ANY, NONE and SINGLE parse
-- in any letter case and reach this walk too; a later section tests them.)
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp95_rows FROM pdb_cypher($Q$MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp95_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp95_dec_rows FROM pdb_cypher($Q$MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp95_dec_hits;
SET plexaridb.count_store_paths = off;
SELECT count(*) AS cp95_dec_rows_off FROM pdb_cypher($Q$MATCH (m:W102P {id: 1})-[r:W102K*1..2]-(f) WHERE ALL(x IN r WHERE x.w) RETURN count(DISTINCT f) AS n$Q$) r;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped)
DROP TABLE cp95, cp95_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W102K','W102L');
DELETE FROM pdb_nodes WHERE node_type = 'W102P';
SELECT public.test_store_build() IS NOT NULL AS cp95_cleanup_rebuild;

-- ============================================================================
-- Other tags on the posts of nearby people: persons within two hops of
-- an anchor, their posts that carry a given tag, and a count of the
-- other tags on those posts, grouped by tag name.  The walk starts from
-- the tag and works back.  The traps: two tag NODES sharing a name are
-- ONE Cypher group (counting per edge would double through the
-- duplicate); a second node carrying the given tag's NAME widens the set
-- of posts, and its own group drops by name; a tag with a null name
-- drops; the exclusion `f.id <> 999` reads a hot property, and the values
-- it cannot hold resolve by Cypher rules (a STRING id is <> 999 and is
-- kept, a MISSING id gives null and is dropped); a middle node with
-- another label still carries two-hop paths; a parallel KNOWS pair lets
-- a trail return to the anchor.
--   Data: persons a(1,id:1) =2 edges= b(2,id:999) - c(3,id:"str");
--   a - x(6,W103X) - c2(7, no id).  Posts 101..108 (creators in
--   parentheses): p1(b) tags T,g1,g3,g4,T2; p2(c) T,g1; p3(e:5) T,g1;
--   p4(b) g1; p5(c2) T,g2; p6(b) T2,g2; p7(e+b) T,g2; p8(a) T,g2.
--   Tags: T(201,'TT') T2(206,'TT') g1(202,'G1') g3(204,'G1')
--   g2(203,'G2') g4(205, no name).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W103K','W103C','W103H');
DELETE FROM pdb_nodes WHERE node_type IN ('W103P','W103X','W103T','W103G');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W103P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (976001, 'W103P', ARRAY['W103P'], '{"id": 1}'),
 (976002, 'W103P', ARRAY['W103P'], '{"id": 999}'),
 (976003, 'W103P', ARRAY['W103P'], '{"id": "str"}'),
 (976005, 'W103P', ARRAY['W103P'], '{"id": 5}'),
 (976006, 'W103X', ARRAY['W103X'], '{"id": 6}'),
 (976007, 'W103P', ARRAY['W103P'], '{}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 976100+g, 'W103G', ARRAY['W103G'], '{}'::jsonb FROM generate_series(1,8) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (976201, 'W103T', ARRAY['W103T'], '{"name": "TT"}'),
 (976206, 'W103T', ARRAY['W103T'], '{"name": "TT"}'),
 (976202, 'W103T', ARRAY['W103T'], '{"name": "G1"}'),
 (976204, 'W103T', ARRAY['W103T'], '{"name": "G1"}'),
 (976203, 'W103T', ARRAY['W103T'], '{"name": "G2"}'),
 (976205, 'W103T', ARRAY['W103T'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (976301, 976001, 976002, 'W103K'), (976302, 976001, 976002, 'W103K'),
 (976303, 976002, 976003, 'W103K'),
 (976304, 976001, 976006, 'W103K'), (976305, 976006, 976007, 'W103K'),
 (976401, 976101, 976002, 'W103C'), (976402, 976102, 976003, 'W103C'),
 (976403, 976103, 976005, 'W103C'), (976404, 976104, 976002, 'W103C'),
 (976405, 976105, 976007, 'W103C'), (976406, 976106, 976002, 'W103C'),
 (976407, 976107, 976005, 'W103C'), (976408, 976107, 976002, 'W103C'),
 (976409, 976108, 976001, 'W103C'),
 (976501, 976101, 976201, 'W103H'), (976502, 976101, 976202, 'W103H'),
 (976503, 976101, 976204, 'W103H'), (976504, 976101, 976205, 'W103H'),
 (976505, 976101, 976206, 'W103H'),
 (976506, 976102, 976201, 'W103H'), (976507, 976102, 976202, 'W103H'),
 (976508, 976103, 976201, 'W103H'), (976509, 976103, 976202, 'W103H'),
 (976510, 976104, 976202, 'W103H'),
 (976511, 976105, 976201, 'W103H'), (976512, 976105, 976203, 'W103H'),
 (976513, 976106, 976206, 'W103H'), (976514, 976106, 976203, 'W103H'),
 (976515, 976107, 976201, 'W103H'), (976516, 976107, 976203, 'W103H'),
 (976517, 976108, 976201, 'W103H'), (976518, 976108, 976203, 'W103H');
SELECT pdb_store_register_hot_property('id','W103P');
SELECT public.test_store_build() AS cp96_built;
CREATE TEMP TABLE cp96 (nm text, mode text, ord int, r jsonb);
CREATE TEMP TABLE cp96_shapes (nm text, q text);
INSERT INTO cp96_shapes VALUES
 ('main', 'MATCH (p:W103P {id: 1})-[:W103K*1..2]-(f:W103P)<-[:W103C]-(post:W103G)-[:W103H]->(t:W103T {name: ''TT''}) WHERE f.id <> 999 WITH DISTINCT post MATCH (post)-[:W103H]->(other:W103T) WHERE other.name <> ''TT'' RETURN other.name AS tagName, count(post) AS postCount ORDER BY postCount DESC, tagName ASC LIMIT 10'),
 ('nofilter', 'MATCH (p:W103P {id: 1})-[:W103K*1..2]-(f:W103P)<-[:W103C]-(post:W103G)-[:W103H]->(t:W103T {name: ''TT''}) WITH DISTINCT post MATCH (post)-[:W103H]->(other:W103T) WHERE other.name <> ''TT'' RETURN other.name AS tagName, count(post) AS postCount ORDER BY postCount DESC, tagName ASC LIMIT 10'),
 ('onehop', 'MATCH (p:W103P {id: 1})-[:W103K*1..1]-(f:W103P)<-[:W103C]-(post:W103G)-[:W103H]->(t:W103T {name: ''TT''}) WITH DISTINCT post MATCH (post)-[:W103H]->(other:W103T) WHERE other.name <> ''TT'' RETURN other.name AS tagName, count(post) AS postCount ORDER BY postCount DESC, tagName ASC LIMIT 10'),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_window', 'MATCH (p:W103P {id: 1})-[:W103K*1..3]-(f:W103P)<-[:W103C]-(post:W103G)-[:W103H]->(t:W103T {name: ''TT''}) WITH DISTINCT post MATCH (post)-[:W103H]->(other:W103T) WHERE other.name <> ''TT'' RETURN other.name AS tagName, count(post) AS postCount ORDER BY postCount DESC, tagName ASC LIMIT 10'),
 ('dec_nohot', 'MATCH (p:W103P {id: 1})-[:W103K*1..2]-(f:W103P)<-[:W103C]-(post:W103G)-[:W103H]->(t:W103T {name: ''TT''}) WHERE f.zz <> 999 WITH DISTINCT post MATCH (post)-[:W103H]->(other:W103T) WHERE other.name <> ''TT'' RETURN other.name AS tagName, count(post) AS postCount ORDER BY postCount DESC, tagName ASC LIMIT 10');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp96_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp96 SELECT nm, md, row_number() OVER (), r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
-- The ordered rows must be IDENTICAL on and off, position by position.
-- ('main' keeps rows through a <> across types: with the fast path off,
-- the pushed-down filter on the walked-to persons must evaluate <> as
-- the Cypher evaluator does, where a non-number passes a numeric <>, or
-- it drops those rows and on and off disagree.)
SELECT nm,
       (SELECT count(*) FROM cp96 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM (SELECT ord, r FROM cp96 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT ord, r FROM cp96 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT ord, r FROM cp96 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT ord, r FROM cp96 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp96_shapes x ORDER BY nm;
-- Print the values.  In 'main', c is kept because "str" <> 999, and a
-- is kept because a trail returns to it.
SELECT ord, r FROM cp96 WHERE nm = 'main' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp96 WHERE nm = 'nofilter' AND mode = 'on' ORDER BY ord;
-- The walk answers (one hit); a filter on a property with no hot property
-- registered makes it decline (no hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp96_rows FROM pdb_cypher((SELECT q FROM cp96_shapes WHERE nm = 'main')) r;
SELECT pdb_count_store_hits() AS cp96_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp96_dec_rows FROM pdb_cypher((SELECT q FROM cp96_shapes WHERE nm = 'dec_nohot')) r;
SELECT pdb_count_store_hits() AS cp96_dec_hits;
-- A node written away from the walk makes the node epoch stale, but the
-- walk still answers.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (976099, 'W103P', ARRAY['W103P'], '{"id": 999}');
SELECT live = built AS w214_cp96_epoch_fresh FROM pdb_store_node_epoch;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS w214_cp96_rows FROM pdb_cypher((SELECT q FROM cp96_shapes WHERE nm = 'main')) r;
SELECT pdb_count_store_hits() AS w214_cp96_stale_write_hits;
-- A hot property changed and changed back is still a change since the
-- build, so the walk declines and the SQL path answers, with the same
-- rows.
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{id}', '11'::jsonb) WHERE node_id = 976001;
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{id}', '1'::jsonb) WHERE node_id = 976001;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp96_stale_rows FROM pdb_cypher((SELECT q FROM cp96_shapes WHERE nm = 'main')) r;
SELECT pdb_count_store_hits() AS cp96_stale_hits;
-- The walk under edges written since the build.  A new post by c (a
-- person two hops out, whose run the walk does not read) is tagged TT
-- and G1.  The tag is now a touched node, so the count reads its run
-- through the view and ANSWERS (one hit) with G1 counted twice, as the
-- path without the fast path counts it; the tag's base run alone would
-- give G1 once.
SELECT public.test_store_build() IS NOT NULL AS w222c_rebuilt;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (976109, 'W103G', ARRAY['W103G'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (976410, 976109, 976003, 'W103C'), (976519, 976109, 976201, 'W103H'), (976520, 976109, 976202, 'W103H');
SELECT pdb_gai_stats_reset();
SELECT r AS w222c_tier FROM pdb_cypher((SELECT q FROM cp96_shapes WHERE nm = 'main')) r;
SELECT pdb_count_store_hits() AS w222c_hits;
SET plexaridb.count_store_paths = off;
SELECT r AS w222c_row_path FROM pdb_cypher((SELECT q FROM cp96_shapes WHERE nm = 'main')) r;
SET plexaridb.count_store_paths = on;
-- A friend written since the build is a new person among the walked-to
-- nodes: the base holds no hot property value for it, so the walk
-- declines (no hit), and the path without the fast path answers the
-- same rows.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (976008, 'W103P', ARRAY['W103P'], '{"id": 8}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (976306, 976001, 976008, 'W103K'), (976411, 976108, 976008, 'W103C');
SELECT pdb_gai_stats_reset();
SELECT r AS w222c_new_friend FROM pdb_cypher((SELECT q FROM cp96_shapes WHERE nm = 'main')) r;
SELECT pdb_count_store_hits() AS w222c_new_friend_hits;
SET plexaridb.count_store_paths = off;
SELECT r AS w222c_new_friend_row_path FROM pdb_cypher((SELECT q FROM cp96_shapes WHERE nm = 'main')) r;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped; hot registration too)
DROP TABLE cp96, cp96_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W103K','W103C','W103H');
DELETE FROM pdb_nodes WHERE node_type IN ('W103P','W103X','W103T','W103G');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W103P';
SELECT public.test_store_build() IS NOT NULL AS cp96_cleanup_rebuild;

-- ============================================================================
-- Chained counts: a variable-length expand, then one more hop, then a
-- count.  The final count reads the CSR (the runs for the edge type, the
-- node-type ids and one bitmap) instead of joining pdb_nodes for each
-- candidate edge.  The data covers deduplication across sources (two
-- sources reach one destination), content with two creators (distinct
-- 1, plain 2), source multiplicity (a node the walk reaches by two
-- trails), a label that drops a neighbour of another label, a self-loop
-- on the counted hop, an endpoint label the edge type implies (W107G
-- edges only ever end at W107C), and the shapes that decline the store
-- read and keep the chained count's SQL: two labels, inline properties,
-- a WHERE left over.
--
-- The expected values, which Neo4j also returns on this data: dist_lab
-- 4, dist_bare 6, dist_out 2, dec_where 3, plain_lab 9, plain_bare 13,
-- plain_out 6, star_cnt 9.  Two mistakes would move them: a proof that
-- the sources need no deduplication which misses aggregates over
-- variables bound between the Aggregate and the variable-length expand
-- would deduplicate the walked-to nodes and undercount the plain rows,
-- and a try_aggregate_pushdown that summed per-source distinct counts
-- would overcount shared destinations.  Every row below holds the
-- expected value in BOTH modes.
--   W107K persons: 1-2, 1-3, 2-3, 3-4 (from 1 at *1..2, p2 is reached
--   by 2 trails, p3 by 2, p4 by 1).
--   W107H (content -> person): c101->p2, c102->p2, c103->p2 AND
--   c103->p3 (two creators), c104->p4, x201->p2 (another label),
--   p3->p3 (a self-loop, of another label than :W107C).
--   W107G (person -> content): p2->c105, p3->c105 (deduplicated),
--   p2->c106.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W107K','W107H','W107G');
DELETE FROM pdb_nodes WHERE node_type IN ('W107P','W107C','W107X');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 971000+g, 'W107P', ARRAY['W107P'], jsonb_build_object('id', g)
FROM generate_series(1,5) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 971100+g, 'W107C', ARRAY['W107C'], jsonb_build_object('id', 100+g)
FROM generate_series(1,6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (971201, 'W107X', ARRAY['W107X'], '{"id": 201}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (971301, 971001, 971002, 'W107K'), (971302, 971001, 971003, 'W107K'),
 (971303, 971002, 971003, 'W107K'), (971304, 971003, 971004, 'W107K'),
 (971401, 971101, 971002, 'W107H'), (971402, 971102, 971002, 'W107H'),
 (971403, 971103, 971002, 'W107H'), (971404, 971103, 971003, 'W107H'),
 (971405, 971104, 971004, 'W107H'), (971406, 971201, 971002, 'W107H'),
 (971407, 971003, 971003, 'W107H'),
 (971501, 971002, 971105, 'W107G'), (971502, 971003, 971105, 'W107G'),
 (971503, 971002, 971106, 'W107G');
SELECT public.test_store_build() AS cp97_built;
CREATE TEMP TABLE cp97 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp97_shapes (nm text, q text);
INSERT INTO cp97_shapes VALUES
 ('dist_lab',   'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c:W107C) RETURN count(DISTINCT c) AS n'),
 ('dist_bare',  'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c) RETURN count(DISTINCT c) AS n'),
 ('plain_lab',  'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c:W107C) RETURN count(c) AS n'),
 ('plain_bare', 'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c) RETURN count(c) AS n'),
 ('dist_out',   'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)-[:W107G]->(c:W107C) RETURN count(DISTINCT c) AS n'),
 ('plain_out',  'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)-[:W107G]->(c) RETURN count(c) AS n'),
 ('one_hop',    'MATCH (a:W107P {id: 1})-[:W107K]-(f:W107P)<-[:W107H]-(c:W107C) RETURN count(DISTINCT c) AS n'),
 ('star_cnt',   'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c:W107C) RETURN count(*) AS n'),
 ('lab_none',   'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c:W107Nope) RETURN count(DISTINCT c) AS n'),  -- label-absent: the case is a label no node carries
 ('dead_type',  'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107ZZZ]-(c) RETURN count(DISTINCT c) AS n'),
 -- These decline the store read and run the chained count's SQL; the values must still match.
 ('dec_2lab',   'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c:W107C:W107X) RETURN count(DISTINCT c) AS n'),
 ('dec_props',  'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c:W107C {id: 101}) RETURN count(DISTINCT c) AS n'),
 ('dec_where',  'MATCH (a:W107P {id: 1})-[:W107K*1..2]-(f:W107P)<-[:W107H]-(c:W107C) WHERE c.id > 101 RETURN count(DISTINCT c) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp97_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp97 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp97 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp97 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp97 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp97 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp97_shapes x ORDER BY nm;
-- The store read answers the plain shapes (one hit in
-- pdb_chained_native_hits()); with inline properties or a WHERE the
-- chained count runs its SQL, so that counter stays UNMOVED while
-- pdb_count_store_hits() still records one hit.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp97_rows FROM pdb_cypher((SELECT q FROM cp97_shapes WHERE nm = 'dist_lab')) r;
SELECT pdb_chained_native_hits() AS cp97_native_hits, pdb_count_store_hits() AS cp97_store_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp97_out_rows FROM pdb_cypher((SELECT q FROM cp97_shapes WHERE nm = 'dist_out')) r;
SELECT pdb_chained_native_hits() AS cp97_out_native_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp97_dec_rows FROM pdb_cypher((SELECT q FROM cp97_shapes WHERE nm = 'dec_props')) r;
SELECT pdb_chained_native_hits() AS cp97_dec_native_hits, pdb_count_store_hits() AS cp97_dec_store_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp97_dec2_rows FROM pdb_cypher((SELECT q FROM cp97_shapes WHERE nm = 'dec_where')) r;
SELECT pdb_chained_native_hits() AS cp97_dec2_native_hits, pdb_count_store_hits() AS cp97_dec2_store_hits;
-- Cleanup (scoped)
DROP TABLE cp97, cp97_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W107K','W107H','W107G');
DELETE FROM pdb_nodes WHERE node_type IN ('W107P','W107C','W107X');
SELECT public.test_store_build() IS NOT NULL AS cp97_cleanup_rebuild;

-- ============================================================================
-- Chained count semantics: the try_aggregate_pushdown cases behind the
-- expected values of the section above.  A global count(DISTINCT) is ONE
-- SQL statement (never a sum of per-source counts, which overcounts
-- shared destinations); a distinct count grouped by a key several sources
-- share, and a mix of distinct and plain counts, DECLINE and are counted
-- from rows; a distinct count does not change with how many times a
-- source is reached; a distinct count grouped by a key unique to each
-- source keeps the pushdown, with one value per source.
--   W108P persons: p1(id 1), p2(id 2, g 'x'), p3(id 3, g 'x').
--   W108K: p1-p2, p1-p3, p2-p3 (p2 and p3 each reachable twice
--   from p1 at *1..2).
--   W108H (person -> content): p2->c1, p3->c1 (the shared dst),
--   p2->c2.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W108K','W108H');
DELETE FROM pdb_nodes WHERE node_type IN ('W108P','W108C');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (970001, 'W108P', ARRAY['W108P'], '{"id": 1}'),
 (970002, 'W108P', ARRAY['W108P'], '{"id": 2, "g": "x"}'),
 (970003, 'W108P', ARRAY['W108P'], '{"id": 3, "g": "x"}'),
 (970101, 'W108C', ARRAY['W108C'], '{"id": 101}'),
 (970102, 'W108C', ARRAY['W108C'], '{"id": 102}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (970201, 970001, 970002, 'W108K'), (970202, 970001, 970003, 'W108K'),
 (970203, 970002, 970003, 'W108K'),
 (970301, 970002, 970101, 'W108H'), (970302, 970003, 970101, 'W108H'),
 (970303, 970002, 970102, 'W108H');
SELECT public.test_store_build() AS cp98_built;
CREATE TEMP TABLE cp98 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp98_shapes (nm text, q text);
INSERT INTO cp98_shapes VALUES
 ('glob_dist',  'MATCH (a:W108P)-[:W108H]->(c) RETURN count(DISTINCT c) AS n'),
 ('merged_grp', 'MATCH (a:W108P)-[:W108H]->(c) RETURN a.g AS g, count(DISTINCT c) AS n'),
 ('mixed_agg',  'MATCH (a:W108P)-[:W108H]->(c) RETURN count(c) AS n1, count(DISTINCT c) AS n2'),
 ('inject_grp', 'MATCH (a:W108P)-[:W108H]->(c) RETURN a.id AS i, count(DISTINCT c) AS n'),
 ('mult_dist',  'MATCH (a:W108P {id: 1})-[:W108K*1..2]-(f:W108P)-[:W108H]->(c) RETURN count(DISTINCT c) AS n'),
 ('mult_plain', 'MATCH (a:W108P {id: 1})-[:W108K*1..2]-(f:W108P)-[:W108H]->(c) RETURN count(c) AS n'),
 ('dedup_keeps','MATCH (a:W108P {id: 1})-[:W108K*1..2]-(f:W108P) RETURN count(DISTINCT f) AS n'),
 ('plain_walk', 'MATCH (a:W108P {id: 1})-[:W108K*1..2]-(f:W108P) RETURN count(f) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp98_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp98 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp98 o WHERE o.nm = x.nm AND mode = 'on')  AS n_on,
       (SELECT count(*) FROM cp98 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp98 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp98 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM cp98 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT r FROM cp98 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp98_shapes x ORDER BY nm;
-- Print the values, which Neo4j also returns on this data.
SELECT r FROM cp98 WHERE nm = 'glob_dist'  AND mode = 'on';
SELECT r FROM cp98 WHERE nm = 'merged_grp' AND mode = 'on';
SELECT r FROM cp98 WHERE nm = 'mixed_agg'  AND mode = 'on';
SELECT r FROM cp98 WHERE nm = 'inject_grp' AND mode = 'on' ORDER BY r;
SELECT r FROM cp98 WHERE nm = 'mult_dist'  AND mode = 'on';
SELECT r FROM cp98 WHERE nm = 'mult_plain' AND mode = 'on';
SELECT r FROM cp98 WHERE nm = 'dedup_keeps' AND mode = 'on';
SELECT r FROM cp98 WHERE nm = 'plain_walk' AND mode = 'on';
-- Cleanup (scoped)
DROP TABLE cp98, cp98_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W108K','W108H');
DELETE FROM pdb_nodes WHERE node_type IN ('W108P','W108C');
SELECT public.test_store_build() IS NOT NULL AS cp98_cleanup_rebuild;

-- ============================================================================
-- Friends of friends ranked by interests shared with the anchor: the
-- friend set, the two-hop nodes minus that set (the NOT-pattern
-- anti-join IS the subtraction), the exclusion `fof.id <> 1` read from a
-- hot property, one multiset of the anchor's interests, a probe of each
-- candidate's run, a top-k by (score DESC, id ASC), and names fetched
-- only for the rows returned.  Data (W110P persons, W110T tags, W110X
-- another label):
--   anchor p1 {id:1}: friends p2 (through TWO parallel edges, so a trail
--   can return to p1 as a candidate, which `fof.id <> 1` then excludes),
--   p3, p6.  Friends of friends: p4 (tags t1, t2: score 3 with the
--   anchor's parallel t1 edge), p5 (t1: 2), p9 (t1: 2; it ties with p5
--   and the id breaks the tie), p7 (no common tags: absent), p8 (NO id
--   property: `<>` over a missing id is null, which excludes it), p6 (a
--   direct friend also reachable at 2 hops: the anti-join removes it).
--   x1 (W110X) sits behind interest edges on both sides; the :W110T
--   label drops it.  W110Q q1..q3 repeat the shape WITHOUT a registered
--   hot id property: the fast path declines, the query runs without it,
--   and the counter stays still.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W110K','W110I','W110QK','W110QI');
DELETE FROM pdb_nodes WHERE node_type IN ('W110P','W110T','W110X','W110Q');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (968001,'W110P',ARRAY['W110P'],'{"id": 1, "fn": "F1", "ln": "L1"}'),
 (968002,'W110P',ARRAY['W110P'],'{"id": 2, "fn": "F2", "ln": "L2"}'),
 (968003,'W110P',ARRAY['W110P'],'{"id": 3, "fn": "F3", "ln": "L3"}'),
 (968004,'W110P',ARRAY['W110P'],'{"id": 4, "fn": "F4", "ln": "L4"}'),
 (968005,'W110P',ARRAY['W110P'],'{"id": 5, "fn": "F5", "ln": "L5"}'),
 (968006,'W110P',ARRAY['W110P'],'{"id": 6, "fn": "F6", "ln": "L6"}'),
 (968007,'W110P',ARRAY['W110P'],'{"id": 7, "fn": "F7", "ln": "L7"}'),
 (968008,'W110P',ARRAY['W110P'],'{"fn": "F8", "ln": "L8"}'),
 (968009,'W110P',ARRAY['W110P'],'{"id": 9, "fn": "F9", "ln": "L9"}'),
 (968101,'W110T',ARRAY['W110T'],'{"id": 101}'),
 (968102,'W110T',ARRAY['W110T'],'{"id": 102}'),
 (968103,'W110T',ARRAY['W110T'],'{"id": 103}'),
 (968111,'W110X',ARRAY['W110X'],'{"id": 111}'),
 (968021,'W110Q',ARRAY['W110Q'],'{"id": 1, "fn": "G1", "ln": "M1"}'),
 (968022,'W110Q',ARRAY['W110Q'],'{"id": 2, "fn": "G2", "ln": "M2"}'),
 (968023,'W110Q',ARRAY['W110Q'],'{"id": 3, "fn": "G3", "ln": "M3"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (968201, 968001, 968002, 'W110K'), (968202, 968001, 968002, 'W110K'),
 (968203, 968001, 968003, 'W110K'), (968204, 968001, 968006, 'W110K'),
 (968205, 968002, 968004, 'W110K'), (968206, 968003, 968004, 'W110K'),
 (968207, 968003, 968005, 'W110K'), (968208, 968002, 968006, 'W110K'),
 (968209, 968002, 968009, 'W110K'), (968210, 968003, 968007, 'W110K'),
 (968211, 968003, 968008, 'W110K'),
 (968301, 968001, 968101, 'W110I'), (968302, 968001, 968101, 'W110I'),
 (968303, 968001, 968102, 'W110I'), (968304, 968001, 968111, 'W110I'),
 (968305, 968004, 968101, 'W110I'), (968306, 968004, 968102, 'W110I'),
 (968307, 968005, 968101, 'W110I'), (968308, 968009, 968101, 'W110I'),
 (968309, 968006, 968101, 'W110I'), (968310, 968007, 968103, 'W110I'),
 (968311, 968008, 968102, 'W110I'), (968312, 968111, 968001, 'W110I'),
 (968401, 968021, 968022, 'W110QK'), (968402, 968022, 968023, 'W110QK'),
 (968403, 968021, 968101, 'W110QI'), (968404, 968023, 968101, 'W110QI');
SELECT pdb_store_register_hot_property('id','W110P');
SELECT public.test_store_build() AS cp99_built;
CREATE TEMP TABLE cp99 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp99_shapes (nm text, q text);
INSERT INTO cp99_shapes VALUES
 ('main',  'MATCH (p:W110P {id: 1})-[:W110K]-(:W110P)-[:W110K]-(fof:W110P) WHERE fof.id <> 1 AND NOT (p)-[:W110K]-(fof) WITH DISTINCT p, fof MATCH (fof)-[:W110I]->(t:W110T)<-[:W110I]-(p) RETURN fof.id AS personId, fof.fn AS firstName, fof.ln AS lastName, count(t) AS commonScore ORDER BY commonScore DESC, personId ASC LIMIT 10'),
 ('lim2',  'MATCH (p:W110P {id: 1})-[:W110K]-(:W110P)-[:W110K]-(fof:W110P) WHERE fof.id <> 1 AND NOT (p)-[:W110K]-(fof) WITH DISTINCT p, fof MATCH (fof)-[:W110I]->(t:W110T)<-[:W110I]-(p) RETURN fof.id AS personId, fof.fn AS firstName, fof.ln AS lastName, count(t) AS commonScore ORDER BY commonScore DESC, personId ASC LIMIT 2'),
 ('noanch','MATCH (p:W110P {id: 999})-[:W110K]-(:W110P)-[:W110K]-(fof:W110P) WHERE fof.id <> 999 AND NOT (p)-[:W110K]-(fof) WITH DISTINCT p, fof MATCH (fof)-[:W110I]->(t:W110T)<-[:W110I]-(p) RETURN fof.id AS personId, fof.fn AS firstName, fof.ln AS lastName, count(t) AS commonScore ORDER BY commonScore DESC, personId ASC LIMIT 10'),
 ('dec_nohot','MATCH (p:W110Q {id: 1})-[:W110QK]-(:W110Q)-[:W110QK]-(fof:W110Q) WHERE fof.id <> 1 AND NOT (p)-[:W110QK]-(fof) WITH DISTINCT p, fof MATCH (fof)-[:W110QI]->(t:W110T)<-[:W110QI]-(p) RETURN fof.id AS personId, fof.fn AS firstName, fof.ln AS lastName, count(t) AS commonScore ORDER BY commonScore DESC, personId ASC LIMIT 10'),
 ('dec_dirs','MATCH (p:W110P {id: 1})-[:W110K]-(:W110P)-[:W110K]-(fof:W110P) WHERE fof.id <> 1 AND NOT (p)-[:W110K]-(fof) WITH DISTINCT p, fof MATCH (fof)<-[:W110I]-(t:W110T)-[:W110I]->(p) RETURN fof.id AS personId, fof.fn AS firstName, fof.ln AS lastName, count(t) AS commonScore ORDER BY commonScore DESC, personId ASC LIMIT 10');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp99_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp99 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp99 o WHERE o.nm = x.nm AND mode = 'on')  AS n_on,
       (SELECT count(*) FROM cp99 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp99 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp99 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp99_shapes x ORDER BY nm;
-- Print the ordered rows, which Neo4j also returns on this data.
SELECT r FROM cp99 WHERE nm = 'main' AND mode = 'on';
SELECT r FROM cp99 WHERE nm = 'lim2' AND mode = 'on';
SELECT r FROM cp99 WHERE nm = 'dec_nohot' AND mode = 'on';
-- The meet answers the main shape (one hit); the shape without a
-- registered hot property runs without it (no hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp99_rows FROM pdb_cypher((SELECT q FROM cp99_shapes WHERE nm = 'main')) r;
SELECT pdb_fof_meet_hits() AS cp99_hits, pdb_count_store_hits() AS cp99_store_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp99_dec_rows FROM pdb_cypher((SELECT q FROM cp99_shapes WHERE nm = 'dec_nohot')) r;
SELECT pdb_fof_meet_hits() AS cp99_dec_hits;
-- A node written away from the walk makes the node epoch stale, but the
-- meet still answers.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (911099, 'W110P', ARRAY['W110P'], '{"id": 999}');
SELECT live = built AS w214_cp99_epoch_fresh FROM pdb_store_node_epoch;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS w214_cp99_rows FROM pdb_cypher((SELECT q FROM cp99_shapes WHERE nm = 'main')) r;
SELECT pdb_fof_meet_hits() AS w214_cp99_stale_write_hits;
-- An edge written AT the walk, a new friend of p that only the delta
-- holds: p is a touched node, so the meet reads its neighbours through
-- the view and answers with the new friend's effect (the counter
-- moves); the query without the fast path agrees.  (A decline this late,
-- after the meet has freed its tables, must not free them a second
-- time.)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (968212, 968001, 968005, 'W110K');
SELECT pdb_gai_stats_reset();
SELECT r FROM pdb_cypher((SELECT q FROM cp99_shapes WHERE nm = 'main')) r;
SELECT pdb_fof_meet_hits() AS w221_cp99_edge_write_hits;
SET plexaridb.count_store_paths = off;
SELECT r FROM pdb_cypher((SELECT q FROM cp99_shapes WHERE nm = 'main')) r;
SET plexaridb.count_store_paths = on;
-- A friend of a friend whose id is a number past the 64-bit integers.  The
-- store refuses to keep an integer column for a property that holds such a
-- number, and the meet needs that column, so it declines before it reads
-- anything (the counter stays still); the rows, that friend's among them,
-- are those of the query without the fast path.  The meet's own query for
-- ids the column does not hold is therefore not reached here: its test of
-- the id's text before the cast to bigint is held by
-- scripts/check-pushed-casts.sh, not by this case.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (968010,'W110P',ARRAY['W110P'],'{"id": 123456789012345678901234, "fn": "F10", "ln": "L10"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (968213, 968002, 968010, 'W110K'), (968313, 968010, 968101, 'W110I');
SELECT public.test_store_build() AS cp99_wide_built;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE cp99_wide AS SELECT 'on' AS mode, r FROM pdb_cypher((SELECT q FROM cp99_shapes WHERE nm = 'main')) r;
SELECT pdb_fof_meet_hits() AS cp99_wide_hits;
SET plexaridb.count_store_paths = off;
INSERT INTO cp99_wide SELECT 'off', r FROM pdb_cypher((SELECT q FROM cp99_shapes WHERE nm = 'main')) r;
SET plexaridb.count_store_paths = on;
SELECT (SELECT count(*) FROM cp99_wide WHERE mode = 'on') AS n_on,
       (SELECT count(*) FROM cp99_wide WHERE mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp99_wide WHERE mode = 'on' EXCEPT ALL SELECT r FROM cp99_wide WHERE mode = 'off') d) AS only_on,
       (SELECT count(*) FROM cp99_wide WHERE mode = 'on' AND r->>'firstName' = 'F10') AS wide_rows;
DELETE FROM pdb_edges WHERE edge_id IN (968213, 968313);
DELETE FROM pdb_nodes WHERE node_id = 968010;
SELECT public.test_store_build() AS cp99_wide_removed;
-- Cleanup (scoped; hot registration too)
DROP TABLE cp99, cp99_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W110K','W110I','W110QK','W110QI');
DELETE FROM pdb_nodes WHERE node_type IN ('W110P','W110T','W110X','W110Q');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W110P';
SELECT public.test_store_build() IS NOT NULL AS cp99_cleanup_rebuild;

-- ============================================================================
-- Distinct chained counts fused with the walk: when the chained count's
-- child is a variable-length expand that the level-by-level walk
-- accepts, and the count is count(DISTINCT dst), the count takes the
-- walked-to nodes as ids from that walk and never builds the child's
-- rows.  Plain counts are counted from rows: they weigh each source by
-- how many trails reach it, which the set of reached nodes does not
-- carry (the multiplicity rule of the count-semantics section above).
--   W112P persons p1..p5 (ids 1..5); W112K: p1-p2 TWICE (parallel edges,
--   so a trail returns to the anchor and p1 itself is reached at
--   *1..2), p1-p3, p2-p3, p3-p4, p4-p5 (p5 is beyond *1..2).
--   W112H (content -> person): c101->p1 (counted only because a trail
--   returns to the anchor), c102->p2, c103->p2 AND c103->p3
--   (deduplicated across sources), c104->p4, c105->p5 (beyond the
--   window), x201 (another label) -> p2.
--   W112G (person -> content): p2->c106, p3->c106 (deduplicated),
--   p4->c107.
-- Counted by hand, and Neo4j returns the same: fused_lab 4, fused_bare
-- 5, fused_out 2, fused_win3 5, multi_anchor 5, filt_sql 3, plain_lab
-- 12, plain_bare 15, dec_sibling 4, dec_bound 1.
--
-- dec_bound's destination is already bound by an earlier MATCH.  A
-- distinct count in try_aggregate_pushdown that ignored the bound
-- destination would answer 5; a check at execution time that the
-- destination variable is unbound makes it decline (a later section
-- tests that check), and the test holds the right answer, 1 (only
-- c101's creator edge reaches the walk, through the anchor a trail
-- returns to).  The fusion declines bound destinations, so its counter
-- stays unmoved.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W112K','W112H','W112G');
DELETE FROM pdb_nodes WHERE node_type IN ('W112P','W112C','W112X');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 966000+g, 'W112P', ARRAY['W112P'], jsonb_build_object('id', g)
FROM generate_series(1,5) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 966100+g, 'W112C', ARRAY['W112C'], jsonb_build_object('id', 100+g)
FROM generate_series(1,7) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (966201, 'W112X', ARRAY['W112X'], '{"id": 201}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (966301, 966001, 966002, 'W112K'), (966302, 966001, 966002, 'W112K'),
 (966303, 966001, 966003, 'W112K'), (966304, 966002, 966003, 'W112K'),
 (966305, 966003, 966004, 'W112K'), (966306, 966004, 966005, 'W112K'),
 (966401, 966101, 966001, 'W112H'), (966402, 966102, 966002, 'W112H'),
 (966403, 966103, 966002, 'W112H'), (966404, 966103, 966003, 'W112H'),
 (966405, 966104, 966004, 'W112H'), (966406, 966105, 966005, 'W112H'),
 (966407, 966201, 966002, 'W112H'),
 (966501, 966002, 966106, 'W112G'), (966502, 966003, 966106, 'W112G'),
 (966503, 966004, 966107, 'W112G');
SELECT public.test_store_build() AS cp100_built;
CREATE TEMP TABLE cp100 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp100_shapes (nm text, q text);
INSERT INTO cp100_shapes VALUES
 ('fused_lab',   'MATCH (a:W112P {id: 1})-[:W112K*1..2]-(f:W112P)<-[:W112H]-(c:W112C) RETURN count(DISTINCT c) AS n'),
 ('fused_bare',  'MATCH (a:W112P {id: 1})-[:W112K*1..2]-(f:W112P)<-[:W112H]-(c) RETURN count(DISTINCT c) AS n'),
 ('fused_out',   'MATCH (a:W112P {id: 1})-[:W112K*1..2]-(f:W112P)-[:W112G]->(c:W112C) RETURN count(DISTINCT c) AS n'),
 ('fused_win3',  'MATCH (a:W112P {id: 1})-[:W112K*1..3]-(f:W112P)<-[:W112H]-(c:W112C) RETURN count(DISTINCT c) AS n'),
 ('multi_anchor','MATCH (a:W112P)-[:W112K*1..2]-(f:W112P)<-[:W112H]-(c:W112C) RETURN count(DISTINCT c) AS n'),
 ('filt_sql',    'MATCH (a:W112P {id: 1})-[:W112K*1..2]-(f:W112P)<-[:W112H]-(c:W112C) WHERE c.id > 101 RETURN count(DISTINCT c) AS n'),
 -- These decline: the fusion's counter must stay UNMOVED for each.
 ('plain_lab',   'MATCH (a:W112P {id: 1})-[:W112K*1..2]-(f:W112P)<-[:W112H]-(c:W112C) RETURN count(c) AS n'),
 ('plain_bare',  'MATCH (a:W112P {id: 1})-[:W112K*1..2]-(f:W112P)<-[:W112H]-(c) RETURN count(c) AS n'),
 ('dec_bound',   'MATCH (c:W112C {id: 101}) MATCH (a:W112P {id: 1})-[:W112K*1..2]-(f:W112P)<-[:W112H]-(c) RETURN count(DISTINCT c) AS n'),
 ('dec_sibling', 'MATCH (a:W112P {id: 1})-[r:W112K]->(x:W112P), (a)-[:W112K*1..2]-(f:W112P)<-[:W112H]-(c:W112C) RETURN count(DISTINCT c) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp100_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp100 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp100 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp100 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp100 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp100 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp100_shapes x ORDER BY nm;
-- The fusion's counter moves ONLY for shapes whose walked-to nodes
-- reached the chained count as ids; the store-read counter
-- (pdb_chained_native_hits) keeps its own record; filt_sql fuses the
-- walk but counts through the chained count's SQL, so the store-read
-- counter does not move.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp100_rows FROM pdb_cypher((SELECT q FROM cp100_shapes WHERE nm = 'fused_lab')) r;
SELECT pdb_chain_frontier_fused_hits() AS cp100_fused, pdb_chained_native_hits() AS cp100_walk;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp100_out_rows FROM pdb_cypher((SELECT q FROM cp100_shapes WHERE nm = 'fused_out')) r;
SELECT pdb_chain_frontier_fused_hits() AS cp100_out_fused;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp100_filt_rows FROM pdb_cypher((SELECT q FROM cp100_shapes WHERE nm = 'filt_sql')) r;
SELECT pdb_chain_frontier_fused_hits() AS cp100_filt_fused, pdb_chained_native_hits() AS cp100_filt_walk, pdb_count_store_hits() AS cp100_filt_store;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp100_plain_rows FROM pdb_cypher((SELECT q FROM cp100_shapes WHERE nm = 'plain_lab')) r;
SELECT pdb_chain_frontier_fused_hits() AS cp100_plain_fused, pdb_chained_native_hits() AS cp100_plain_walk;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp100_bound_rows FROM pdb_cypher((SELECT q FROM cp100_shapes WHERE nm = 'dec_bound')) r;
SELECT pdb_chain_frontier_fused_hits() AS cp100_bound_fused;
SELECT pdb_gai_stats_reset();
-- dec_sibling: r is a relationship of the walk's MATCH clause, which the
-- walk may not use again; the level-by-level walk cannot leave out a
-- different relationship for each row, so it declines (0) and the query
-- is counted from rows, answering 4.
SELECT count(*) AS cp100_sib_rows FROM pdb_cypher((SELECT q FROM cp100_shapes WHERE nm = 'dec_sibling')) r;
SELECT pdb_chain_frontier_fused_hits() AS cp100_sib_fused;
-- Cleanup (scoped)
DROP TABLE cp100, cp100_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W112K','W112H','W112G');
DELETE FROM pdb_nodes WHERE node_type IN ('W112P','W112C','W112X');
SELECT public.test_store_build() IS NOT NULL AS cp100_cleanup_rebuild;

-- ============================================================================
-- Aggregate pushdowns respect bound input variables.  A destination
-- bound by an earlier MATCH (or carried through WITH) is a CONSTRAINT
-- that the SQL of try_aggregate_pushdown and try_dst_grouped_pushdown
-- does not express, so an input row whose destination or edge variable
-- is already bound makes both decline, and the general executor counts
-- (otherwise the global distinct count would answer 2 for 1 and the
-- grouped spelling would invent a group that does not exist).
-- try_topn_degree_pushdown answers only when the node scan below is a
-- bare label scan: its SQL restricts the sources by that label alone.
--   W113P persons p1..p3 (ids 1..3); W113K: p1->p2, p1->p3;
--   W113H (content -> person): c101->p2, c102->p3.
--   W113Q q1(201)-[:W113QK]->q2(202); q3(203) is not connected to q1;
--   W113QG: q2->d1, q3->d2, q3->d3 (q3 has the HIGHER degree, so a
--   global top-k in SQL would rank it first even for an input set that
--   excludes it).
-- The expected values, which Neo4j also returns: bound_glob 1,
-- bound_star 1, bound_grp one row (101, 1), bound_with 1, free_glob 2,
-- free_grp (101,1)+(102,1), topn_scan (q3,2),(q2,1), topn_vexp (q2,1).
-- free_grp's cids are numbers (101), not strings ("101"): the
-- destination-grouped pushdown reads its group keys with the jsonb
-- arrow -> (a later section tests this); reading them with ->> would
-- turn them into strings, which would show here as quoted cids.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W113K','W113H','W113QK','W113QG');
DELETE FROM pdb_nodes WHERE node_type IN ('W113P','W113C','W113Q','W113D');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (965001, 'W113P', ARRAY['W113P'], '{"id": 1}'),
 (965002, 'W113P', ARRAY['W113P'], '{"id": 2}'),
 (965003, 'W113P', ARRAY['W113P'], '{"id": 3}'),
 (965101, 'W113C', ARRAY['W113C'], '{"id": 101}'),
 (965102, 'W113C', ARRAY['W113C'], '{"id": 102}'),
 (965201, 'W113Q', ARRAY['W113Q'], '{"id": 201}'),
 (965202, 'W113Q', ARRAY['W113Q'], '{"id": 202}'),
 (965203, 'W113Q', ARRAY['W113Q'], '{"id": 203}'),
 (965211, 'W113D', ARRAY['W113D'], '{"id": 211}'),
 (965212, 'W113D', ARRAY['W113D'], '{"id": 212}'),
 (965213, 'W113D', ARRAY['W113D'], '{"id": 213}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (965301, 965001, 965002, 'W113K'), (965302, 965001, 965003, 'W113K'),
 (965401, 965101, 965002, 'W113H'), (965402, 965102, 965003, 'W113H'),
 (965501, 965201, 965202, 'W113QK'),
 (965601, 965202, 965211, 'W113QG'), (965602, 965203, 965212, 'W113QG'),
 (965603, 965203, 965213, 'W113QG');
SELECT public.test_store_build() AS cp101_built;
CREATE TEMP TABLE cp101 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp101_shapes (nm text, q text);
INSERT INTO cp101_shapes VALUES
 ('bound_glob', 'MATCH (c:W113C {id: 101}) MATCH (a:W113P {id: 1})-[:W113K*1..2]-(f:W113P)<-[:W113H]-(c) RETURN count(DISTINCT c) AS n'),
 ('bound_star', 'MATCH (c:W113C {id: 101}) MATCH (a:W113P {id: 1})-[:W113K*1..2]-(f:W113P)<-[:W113H]-(c) RETURN count(*) AS n'),
 ('bound_grp',  'MATCH (c:W113C {id: 101}) MATCH (a:W113P {id: 1})-[:W113K*1..2]-(f:W113P)<-[:W113H]-(c) RETURN c.id AS cid, count(*) AS n'),
 ('bound_with', 'MATCH (c:W113C {id: 101}) WITH c MATCH (a:W113P {id: 1})-[:W113K*1..2]-(f:W113P)<-[:W113H]-(c) RETURN count(DISTINCT c) AS n'),
 -- controls: the same chains with the destination FRESH
 ('free_glob',  'MATCH (a:W113P {id: 1})-[:W113K*1..2]-(f:W113P)<-[:W113H]-(c) RETURN count(DISTINCT c) AS n'),
 ('free_grp',   'MATCH (a:W113P {id: 1})-[:W113K*1..2]-(f:W113P)<-[:W113H]-(c) RETURN c.id AS cid, count(*) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp101_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp101 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp101 o WHERE o.nm = x.nm AND mode = 'on')  AS n_on,
       (SELECT count(*) FROM cp101 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp101 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp101 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp101_shapes x ORDER BY nm;
-- Print the values, which Neo4j also returns on this data.
SELECT r FROM cp101 WHERE nm = 'bound_glob' AND mode = 'on';
SELECT r FROM cp101 WHERE nm = 'bound_star' AND mode = 'on';
SELECT r FROM cp101 WHERE nm = 'bound_grp'  AND mode = 'on' ORDER BY r;
SELECT r FROM cp101 WHERE nm = 'bound_with' AND mode = 'on';
SELECT r FROM cp101 WHERE nm = 'free_glob'  AND mode = 'on';
SELECT r FROM cp101 WHERE nm = 'free_grp'   AND mode = 'on' ORDER BY r;
-- The top-N degree pair.  With count_store_paths OFF the query reaches
-- try_topn_degree_pushdown (the degree tiers come before it when on);
-- the LOG lines in the expected output show which pushdown ran.
-- topn_scan: the bare label scan that try_topn_degree_pushdown answers
-- (its node fetch returns the labels as a list, not the raw text[] as
-- the literal "{W113Q}").
SET plexaridb.count_store_paths = off;
SET client_min_messages = log;
SET plexaridb.log_expand_sql = on;
SELECT r FROM pdb_cypher('MATCH (m:W113Q)-[:W113QG]->(d) RETURN m, count(d) AS n ORDER BY n DESC LIMIT 2') r;
-- topn_vexp: a variable-length expand below is an input set that
-- try_topn_degree_pushdown's SQL cannot see, so it must NOT answer (no
-- try_topn LOG line below; its GLOBAL SQL would rank q3, which the walk
-- does not reach, first).  The pushdown that answers instead returns a
-- row carrying the whole node m: the group key lands in the positional
-- slot its consumer reads (a later section tests this); a key written
-- past that slot would show as a null m.
SELECT r FROM pdb_cypher('MATCH (a:W113Q {id: 201})-[:W113QK*1..1]-(m:W113Q)-[:W113QG]->(d) RETURN m, count(d) AS n ORDER BY n DESC LIMIT 5') r;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
SET plexaridb.count_store_paths = on;
-- The same query at the default settings returns the whole node too.
SELECT r FROM pdb_cypher('MATCH (a:W113Q {id: 201})-[:W113QK*1..1]-(m:W113Q)-[:W113QG]->(d) RETURN m, count(d) AS n ORDER BY n DESC LIMIT 5') r;
-- Cleanup (scoped)
DROP TABLE cp101, cp101_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W113K','W113H','W113QK','W113QG');
DELETE FROM pdb_nodes WHERE node_type IN ('W113P','W113C','W113Q','W113D');
SELECT public.test_store_build() IS NOT NULL AS cp101_cleanup_rebuild;

-- ============================================================================
-- Runs sorted by neighbour type, and edge types proven functional.
-- Within each run, the section for one (edge type, direction) is also
-- sorted by the neighbour's node type, so a labeled count reads the
-- LENGTH of one sub-range, with no read of each entry's type; an edge
-- type that the build's counts prove functional on the neighbour side
-- (no node has two edges of the type there) needs no deduplication at
-- all.  Otherwise the count iterates over the run;
-- plexaridb.csr_ntype_runs = off refuses the same way a store built
-- without the sorted sections does.
--   W114P p1..p3; W114K: p1->p2, p1->p3 (the walk reaches p2 and p3).
--   W114H (functional: every source has ONE outgoing H):
--   c101->p2, c102->p2, c103->p3, x201->p2 (another label), p2->p2
--   (a self-loop; p2 is a person, so the labeled sub-range excludes it).
--   W114N (NON-functional: c101 has TWO parallel N edges):
--   c101->p2, c101->p2, c102->p3.
--   W114G (walked outgoing; functional at the destination): p2->g301,
--   p3->g302.
--   W114M (NOT functional at the destination: g301 has two incoming M):
--   p2->g301, p3->g301.
-- The expected values, which Neo4j also returns: f_lab_dist 3,
-- f_lab_plain 3, f_bare_dist 5, f_bare_plain 5, nf_dist 2,
-- nf_bare_dist 2, out_dist 2, out_nf_dist 1.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W114K','W114H','W114N','W114G','W114M');
DELETE FROM pdb_nodes WHERE node_type IN ('W114P','W114C','W114X','W114G');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (964001, 'W114P', ARRAY['W114P'], '{"id": 1}'),
 (964002, 'W114P', ARRAY['W114P'], '{"id": 2}'),
 (964003, 'W114P', ARRAY['W114P'], '{"id": 3}'),
 (964101, 'W114C', ARRAY['W114C'], '{"id": 101}'),
 (964102, 'W114C', ARRAY['W114C'], '{"id": 102}'),
 (964103, 'W114C', ARRAY['W114C'], '{"id": 103}'),
 (964201, 'W114X', ARRAY['W114X'], '{"id": 201}'),
 (964301, 'W114G', ARRAY['W114G'], '{"id": 301}'),
 (964302, 'W114G', ARRAY['W114G'], '{"id": 302}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (964401, 964001, 964002, 'W114K'), (964402, 964001, 964003, 'W114K'),
 (964501, 964101, 964002, 'W114H'), (964502, 964102, 964002, 'W114H'),
 (964503, 964103, 964003, 'W114H'), (964504, 964201, 964002, 'W114H'),
 (964509, 964002, 964002, 'W114H'),
 (964601, 964101, 964002, 'W114N'), (964602, 964101, 964002, 'W114N'),
 (964603, 964102, 964003, 'W114N'),
 (964701, 964002, 964301, 'W114G'), (964702, 964003, 964302, 'W114G'),
 (964801, 964002, 964301, 'W114M'), (964802, 964003, 964301, 'W114M');
SELECT public.test_store_build() AS cp102_built;
CREATE TEMP TABLE cp102 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp102_shapes (nm text, q text);
INSERT INTO cp102_shapes VALUES
 ('f_lab_dist',   'MATCH (a:W114P {id: 1})-[:W114K*1..2]-(f:W114P)<-[:W114H]-(c:W114C) RETURN count(DISTINCT c) AS n'),
 ('f_lab_plain',  'MATCH (a:W114P {id: 1})-[:W114K*1..2]-(f:W114P)<-[:W114H]-(c:W114C) RETURN count(c) AS n'),
 ('f_bare_dist',  'MATCH (a:W114P {id: 1})-[:W114K*1..2]-(f:W114P)<-[:W114H]-(c) RETURN count(DISTINCT c) AS n'),
 ('f_bare_plain', 'MATCH (a:W114P {id: 1})-[:W114K*1..2]-(f:W114P)<-[:W114H]-(c) RETURN count(c) AS n'),
 ('nf_dist',      'MATCH (a:W114P {id: 1})-[:W114K*1..2]-(f:W114P)<-[:W114N]-(c:W114C) RETURN count(DISTINCT c) AS n'),
 ('nf_bare_dist', 'MATCH (a:W114P {id: 1})-[:W114K*1..2]-(f:W114P)<-[:W114N]-(c) RETURN count(DISTINCT c) AS n'),
 ('out_dist',     'MATCH (a:W114P {id: 1})-[:W114K*1..2]-(f:W114P)-[:W114G]->(g:W114G) RETURN count(DISTINCT g) AS n'),
 ('out_nf_dist',  'MATCH (a:W114P {id: 1})-[:W114K*1..2]-(f:W114P)-[:W114M]->(g:W114G) RETURN count(DISTINCT g) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp102_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp102 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp102 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp102 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp102 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp102 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp102_shapes x ORDER BY nm;
-- The counter moves ONLY when the count needs no iteration; the
-- non-functional shapes iterate over their sub-range (nf_dist) or the
-- whole range and leave it unmoved.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp102_r1 FROM pdb_cypher((SELECT q FROM cp102_shapes WHERE nm = 'f_lab_dist')) r;
SELECT pdb_functional_count_hits() AS cp102_fast1, pdb_chained_native_hits() AS cp102_walk1;
SELECT count(*) AS cp102_r2 FROM pdb_cypher((SELECT q FROM cp102_shapes WHERE nm = 'nf_dist')) r;
SELECT pdb_functional_count_hits() AS cp102_fast_nf;
SELECT count(*) AS cp102_r3 FROM pdb_cypher((SELECT q FROM cp102_shapes WHERE nm = 'f_lab_plain')) r;
SELECT count(*) AS cp102_r4 FROM pdb_cypher((SELECT q FROM cp102_shapes WHERE nm = 'out_dist')) r;
SELECT pdb_functional_count_hits() AS cp102_fast_more;
-- Switching the reader off refuses as a store without the sorted
-- sections would: the values are identical and the counter does not move.
SET plexaridb.csr_ntype_runs = off;
SELECT r FROM pdb_cypher((SELECT q FROM cp102_shapes WHERE nm = 'f_lab_dist')) r;
SELECT r FROM pdb_cypher((SELECT q FROM cp102_shapes WHERE nm = 'f_lab_plain')) r;
SELECT r FROM pdb_cypher((SELECT q FROM cp102_shapes WHERE nm = 'out_dist')) r;
SELECT pdb_functional_count_hits() AS cp102_fast_gucoff;
SET plexaridb.csr_ntype_runs = on;
-- Cleanup (scoped)
DROP TABLE cp102, cp102_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W114K','W114H','W114N','W114G','W114M');
DELETE FROM pdb_nodes WHERE node_type IN ('W114P','W114C','W114X','W114G');
SELECT public.test_store_build() IS NOT NULL AS cp102_cleanup_rebuild;

-- ============================================================================
-- Destination-grouped keys are exact jsonb values.  The pushdown reads
-- keys with the jsonb arrow ->, not ->> (which turns every key into a
-- string: {k: 7} would group as "7", as free_grp above shows), and
-- reads each key back as binary jsonb, as the degree tier does.  SQL
-- null and JSON null rows FOLD into Cypher's one null group; an ORDER BY
-- on a group key is not pushed into SQL (the Sort above orders in C
-- with Cypher semantics), and neither is the LIMIT (folding can move a
-- summed count past a cut SQL already made).
--   W115P a(1); W115C c101..c108 with k = 7, 7, 9, true, 's',
--   (missing), an explicit JSON null (raw INSERT), 10; W115H a->each.
--   W115Q q1-[:W115QK]->q2, q1->q3, q2->q3 (q2 and q3 are each reached
--   twice at *1..2); W115H2: q2->d1 (k 5), q3->d2 (k 6), which compare
--   the branch that sums path multiplicities with count(DISTINCT).
-- The expected values, which Neo4j also returns: types (7,2),(9,1),
-- (true,1),("s",1),(null,2),(10,1); ord_key 7 then 9 then 10 (text
-- order would put 10 first); mult (5,2),(6,2); mdist (5,1),(6,1).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W115H','W115QK','W115H2');
DELETE FROM pdb_nodes WHERE node_type IN ('W115P','W115C','W115Q','W115D');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (963001, 'W115P', ARRAY['W115P'], '{"id": 1}'),
 (963101, 'W115C', ARRAY['W115C'], '{"id": 101, "k": 7}'),
 (963102, 'W115C', ARRAY['W115C'], '{"id": 102, "k": 7}'),
 (963103, 'W115C', ARRAY['W115C'], '{"id": 103, "k": 9}'),
 (963104, 'W115C', ARRAY['W115C'], '{"id": 104, "k": true}'),
 (963105, 'W115C', ARRAY['W115C'], '{"id": 105, "k": "s"}'),
 (963106, 'W115C', ARRAY['W115C'], '{"id": 106}'),
 (963107, 'W115C', ARRAY['W115C'], '{"id": 107, "k": null}'),
 (963108, 'W115C', ARRAY['W115C'], '{"id": 108, "k": 10}'),
 (963201, 'W115Q', ARRAY['W115Q'], '{"id": 201}'),
 (963202, 'W115Q', ARRAY['W115Q'], '{"id": 202}'),
 (963203, 'W115Q', ARRAY['W115Q'], '{"id": 203}'),
 (963211, 'W115D', ARRAY['W115D'], '{"id": 211, "k": 5}'),
 (963212, 'W115D', ARRAY['W115D'], '{"id": 212, "k": 6}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 963300+g, 963001, 963100+g, 'W115H' FROM generate_series(1,8) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (963401, 963201, 963202, 'W115QK'), (963402, 963201, 963203, 'W115QK'),
 (963403, 963202, 963203, 'W115QK'),
 (963501, 963202, 963211, 'W115H2'), (963502, 963203, 963212, 'W115H2');
SELECT public.test_store_build() AS cp103_built;
CREATE TEMP TABLE cp103 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp103_shapes (nm text, q text);
INSERT INTO cp103_shapes VALUES
 ('types',     'MATCH (a:W115P {id: 1})-[:W115H]->(c) RETURN c.k AS k, count(*) AS n'),
 ('types_row', 'MATCH (a:W115P {id: 1})-[:W115H]->(c) WITH c.k AS k RETURN k, count(*) AS n'),
 ('ord_key',   'MATCH (a:W115P {id: 1})-[:W115H]->(c) WHERE c.k IN [7, 9, 10] RETURN c.k AS k, count(*) AS n ORDER BY k'),
 ('dist',      'MATCH (a:W115P {id: 1})-[:W115H]->(c) RETURN c.k AS k, count(DISTINCT c) AS n'),
 ('mult',      'MATCH (x:W115Q {id: 201})-[:W115QK*1..2]-(m:W115Q)-[:W115H2]->(d) RETURN d.k AS k, count(*) AS n'),
 ('mdist',     'MATCH (x:W115Q {id: 201})-[:W115QK*1..2]-(m:W115Q)-[:W115H2]->(d) RETURN d.k AS k, count(DISTINCT d) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp103_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp103 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp103 o WHERE o.nm = x.nm AND mode = 'on')  AS n_on,
       (SELECT count(*) FROM cp103 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp103 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp103 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp103_shapes x ORDER BY nm;
-- Print the values.  types_row spells the same aggregate through WITH,
-- which is counted from rows; identical values show that the pushdown,
-- counting from rows and Neo4j agree.
SELECT r FROM cp103 WHERE nm = 'types'     AND mode = 'on' ORDER BY r;
SELECT r FROM cp103 WHERE nm = 'types_row' AND mode = 'on' ORDER BY r;
-- ord_key rows arrive in Cypher numeric order (a text comparison would
-- put 10 before 9); the query keeps their arrival order through
-- row_number().
SELECT o.r FROM (SELECT r, row_number() OVER () AS seq FROM cp103 c WHERE c.nm = 'ord_key' AND mode = 'on') o ORDER BY o.seq;
SELECT r FROM cp103 WHERE nm = 'dist'  AND mode = 'on' ORDER BY r;
SELECT r FROM cp103 WHERE nm = 'mult'  AND mode = 'on' ORDER BY r;
SELECT r FROM cp103 WHERE nm = 'mdist' AND mode = 'on' ORDER BY r;
-- An ORDER BY on the aggregate alone is still pushed into SQL: the
-- logged SQL shows it ran, and its ORDER BY names no group-key
-- expression.
SET client_min_messages = log;
SET plexaridb.log_expand_sql = on;
SELECT r FROM pdb_cypher('MATCH (a:W115P {id: 1})-[:W115H]->(c) RETURN c.k AS k, count(*) AS n ORDER BY n DESC') r ORDER BY r;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
-- Cleanup (scoped)
DROP TABLE cp103, cp103_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W115H','W115QK','W115H2');
DELETE FROM pdb_nodes WHERE node_type IN ('W115P','W115C','W115Q','W115D');
SELECT public.test_store_build() IS NOT NULL AS cp103_cleanup_rebuild;

-- ============================================================================
-- Degree reads that respect the run order, and labeled probes of one
-- sub-range.  (1) degree_of_run merges the two directions of an
-- undirected count(DISTINCT x) with two pointers, and follows the order
-- flag in the store FILE (never the reader's setting: a setting cannot
-- un-sort data on disk).  Runs sorted by (neighbour type, index) make a
-- merge that compares indices alone count a reciprocal neighbour twice
-- when another neighbour type sits between.  (2) COUNT {} and EXISTS {}
-- accept one label on the free node when that label stands for a node
-- type (every node of the type has exactly that label); the degree code
-- answers from that type's sub-range of the run.
--   The order is DETERMINISTIC: node ids fix the CSR index order, and
--   the first node seen fixes the order types are numbered in --
--   t:W116X (962001, numbers X first), b:W116Y (962002, LOW index),
--   a:W116X (962003, HIGH index), f:W116F (962004); W116T: f->a, a->f
--   (reciprocal), f->b, plus a second, parallel f->a; s:W116S (962005)
--   with a W116T self-loop.  W116M (962006) carries TWO labels, so
--   :W116M does not stand for a node type, and the labeled probe
--   declines to SQL.
-- The expected values, which Neo4j also returns: dist_both 3 /
-- plain_both 5 (a merge by index alone answers 4 distinct, counting the
-- reciprocal a twice), dist_dir 3, self dist/plain 1/1, cx 2, cy 1, cf
-- 0, ctot 4, ex true, ey false, cm 1 (through SQL; :W116M has two
-- labels).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W116T';
DELETE FROM pdb_nodes WHERE node_type IN ('W116X','W116Y','W116F','W116S','W116M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (962001, 'W116X', ARRAY['W116X'], '{"id": 9}'),
 (962002, 'W116Y', ARRAY['W116Y'], '{"id": 2}'),
 (962003, 'W116X', ARRAY['W116X'], '{"id": 3}'),
 (962004, 'W116F', ARRAY['W116F'], '{"id": 1}'),
 (962005, 'W116S', ARRAY['W116S'], '{"id": 5}'),
 (962006, 'W116M', ARRAY['W116M','W116MM'], '{"id": 6}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (962101, 962004, 962003, 'W116T'),   -- f->a
 (962102, 962003, 962004, 'W116T'),   -- a->f (reciprocal)
 (962103, 962004, 962002, 'W116T'),   -- f->b
 (962104, 962004, 962003, 'W116T'),   -- f->a again (parallel)
 (962105, 962005, 962005, 'W116T'),   -- s self-loop
 (962106, 962004, 962006, 'W116T');   -- f->m (a destination with two labels)
SELECT public.test_store_build() AS cp104_built;
-- (1) The values must be identical with the READER setting off: the
-- merge follows the order flag in the file.
SELECT r FROM pdb_cypher('MATCH (f:W116F)-[:W116T]-(x) RETURN f.id AS fid, count(DISTINCT x) AS n, count(x) AS p') r;
SELECT r FROM pdb_cypher('MATCH (f:W116F)-[:W116T]->(x) RETURN f.id AS fid, count(DISTINCT x) AS n') r;
SELECT r FROM pdb_cypher('MATCH (s:W116S)-[:W116T]-(x) RETURN s.id AS sid, count(DISTINCT x) AS n, count(x) AS p') r;
SET plexaridb.csr_ntype_runs = off;
SELECT r FROM pdb_cypher('MATCH (f:W116F)-[:W116T]-(x) RETURN f.id AS fid, count(DISTINCT x) AS n, count(x) AS p') r;
SET plexaridb.csr_ntype_runs = on;
-- Grouping by the bare node sends the count to the degree tier, which
-- uses the same merge.
SELECT r->'n' AS n FROM pdb_cypher('MATCH (f:W116F)-[:W116T]-(x) RETURN f, count(DISTINCT x) AS n') r;
-- (2) Labeled COUNT {} and EXISTS {}: the probe answers (the counter
-- moves) with exact values.
SELECT pdb_gai_stats_reset();
SELECT r FROM pdb_cypher('MATCH (f:W116F) RETURN COUNT { (f)-[:W116T]->(:W116X) } AS cx, COUNT { (f)-[:W116T]->(:W116Y) } AS cy, COUNT { (f)-[:W116T]->(:W116S) } AS cf, COUNT { (f)-[:W116T]->() } AS ctot') r;
SELECT r FROM pdb_cypher('MATCH (f:W116F) RETURN EXISTS { (f)<-[:W116T]-(:W116X) } AS ex, EXISTS { (f)<-[:W116T]-(:W116Y) } AS ey') r;
SELECT pdb_subq_csr_probe_hits() AS cp104_probe_hits;
-- The destination label with two labels per node stands for no node
-- type: the probe declines, the SQL path answers, and the counter stays
-- put.
SELECT r FROM pdb_cypher('MATCH (f:W116F) RETURN COUNT { (f)-[:W116T]->(:W116M) } AS cm') r;
SELECT pdb_subq_csr_probe_hits() AS cp104_dec_hits;
-- With the probe's setting off, the SQL path answers identically and
-- the counter does not move.
SET plexaridb.subq_degree_probe = off;
SELECT r FROM pdb_cypher('MATCH (f:W116F) RETURN COUNT { (f)-[:W116T]->(:W116X) } AS cx, COUNT { (f)-[:W116T]->(:W116Y) } AS cy') r;
SET plexaridb.subq_degree_probe = on;
SELECT pdb_subq_csr_probe_hits() AS cp104_off_hits;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W116T';
DELETE FROM pdb_nodes WHERE node_type IN ('W116X','W116Y','W116F','W116S','W116M');
SELECT public.test_store_build() IS NOT NULL AS cp104_cleanup_rebuild;

-- ============================================================================
-- Grouped, labeled distinct counts go to the degree tier.
-- count(DISTINCT dst) grouped by a PROPERTY key is a sum of per-source
-- set sizes, which is exact only when no two sources with neighbours
-- share a key value.  The grouping code answers it from the label scan
-- (each source once, every key fetched as tier B fetches it) and
-- declines LATE when a shared key appears, since a union, not a sum, is
-- then needed; counting from rows gets the union right.
--   W117P p1(id 1, g 'x'), p2(id 2, g 'x'), p4(id 4, no g),
--   p5(id 5, no g); W117T t1..t3; W117I: p1->t1,t2; p2->t2,t3
--   (OVERLAP at t2: group 'x' union = 3, a naive sum = 4);
--   p4->t1; p5->t3 (both keyless: the NULL group shares too).
-- p10 (id 10, one edge) checks that ties on the key break NUMERICALLY:
-- text order puts "10" before "4", so ordered output that compares
-- numbers as text would keep the wrong rows at the LIMIT.
-- p10 also SHARES t1 with p4, so the null group has overlap too: the
-- distinct union {t1,t3} is 2 where a plain sum says 3.
-- The expected values, which Neo4j also returns: by_id (1,2),(2,2),
-- (4,1),(5,1),(10,1); by_g_dist ('x',3),(null,2); by_g_plain ('x',4),
-- (null,3); by_id_sorted top-4 = (1,2),(2,2),(4,1),(5,1), NOT (10,1).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W117I';
DELETE FROM pdb_nodes WHERE node_type IN ('W117P','W117T');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (961001, 'W117P', ARRAY['W117P'], '{"id": 1, "g": "x"}'),
 (961002, 'W117P', ARRAY['W117P'], '{"id": 2, "g": "x"}'),
 (961004, 'W117P', ARRAY['W117P'], '{"id": 4}'),
 (961005, 'W117P', ARRAY['W117P'], '{"id": 5}'),
 (961010, 'W117P', ARRAY['W117P'], '{"id": 10}'),
 (961011, 'W117T', ARRAY['W117T'], '{"id": 11}'),
 (961012, 'W117T', ARRAY['W117T'], '{"id": 12}'),
 (961013, 'W117T', ARRAY['W117T'], '{"id": 13}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (961101, 961001, 961011, 'W117I'), (961102, 961001, 961012, 'W117I'),
 (961103, 961002, 961012, 'W117I'), (961104, 961002, 961013, 'W117I'),
 (961105, 961004, 961011, 'W117I'), (961106, 961005, 961013, 'W117I'),
 (961107, 961010, 961011, 'W117I');
SELECT public.test_store_build() AS cp105_built;
CREATE TEMP TABLE cp105 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp105_shapes (nm text, q text);
INSERT INTO cp105_shapes VALUES
 ('by_id',        'MATCH (p:W117P)-[:W117I]->(t:W117T) RETURN p.id AS pid, count(DISTINCT t) AS n'),
 ('by_g_dist',    'MATCH (p:W117P)-[:W117I]->(t:W117T) RETURN p.g AS grp, count(DISTINCT t) AS n'),
 ('by_g_plain',   'MATCH (p:W117P)-[:W117I]->(t:W117T) RETURN p.g AS grp, count(t) AS n'),
 ('by_id_sorted', 'MATCH (p:W117P)-[:W117I]->(t:W117T) RETURN p.id AS pid, count(DISTINCT t) AS n ORDER BY n DESC, pid LIMIT 4');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp105_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp105 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp105 o WHERE o.nm = x.nm AND mode = 'on')  AS n_on,
       (SELECT count(*) FROM cp105 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp105 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp105 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp105_shapes x ORDER BY nm;
-- Print the values.  The shared key 'x', whose neighbour sets OVERLAP,
-- answers the UNION (3; a plain per-source sum says 4) through the late
-- decline; the sources without the key form the shared NULL group (2,
-- by the same rule).
SELECT r FROM cp105 WHERE nm = 'by_id'      AND mode = 'on' ORDER BY r;
SELECT r FROM cp105 WHERE nm = 'by_g_dist'  AND mode = 'on' ORDER BY r;
SELECT r FROM cp105 WHERE nm = 'by_g_plain' AND mode = 'on' ORDER BY r;
SELECT r FROM cp105 WHERE nm = 'by_id_sorted' AND mode = 'on' ORDER BY r;
-- Cleanup (scoped)
DROP TABLE cp105, cp105_shapes;
DELETE FROM pdb_edges WHERE edge_type = 'W117I';
DELETE FROM pdb_nodes WHERE node_type IN ('W117P','W117T');
SELECT public.test_store_build() IS NOT NULL AS cp105_cleanup_rebuild;

-- ============================================================================
-- The friend-of-friend anti-join count walks sets.  count(DISTINCT fof)
-- over (p {id})-[:K]-(f)-[:K]-(fof) WHERE NOT (p)-[:K]-(fof) AND
-- fof.id <> $p is the size of (the two-hop nodes minus the friend set),
-- under relationship uniqueness and the `fof.id <> $p` exclusion (read
-- from a hot property; the values it cannot hold are resolved by ONE
-- batched SQL statement with exact <> semantics).
--   W118P p(1), f1(2), f2(3), c1(4), c2(5), c3(NO id: <> over null
--   drops it), c4(id 'x': a string is <> 1, so it is kept); W118K: p-f1
--   TWICE (parallel edges: a trail returns to p, which the <> then
--   excludes), p-f2, f1-c1, f2-c1 (a shared friend of friends), f1-f2
--   (friends are also friends of friends; the anti-join removes them),
--   f2-c2, f1-c3, f1-c4.
--   W118Q q(11)-qf(12)-qc(13) has NO hot property registered: the shape
--   that declines (counted from rows, the counter unmoved).
-- The expected values, which Neo4j also returns: main 3 (c1, c2, c4),
-- labeled 3, q_dec 1, no_anchor 0.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W118K','W118QK');
DELETE FROM pdb_nodes WHERE node_type IN ('W118P','W118Q');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W118P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (960001, 'W118P', ARRAY['W118P'], '{"id": 1}'),
 (960002, 'W118P', ARRAY['W118P'], '{"id": 2}'),
 (960003, 'W118P', ARRAY['W118P'], '{"id": 3}'),
 (960004, 'W118P', ARRAY['W118P'], '{"id": 4}'),
 (960005, 'W118P', ARRAY['W118P'], '{"id": 5}'),
 (960006, 'W118P', ARRAY['W118P'], '{}'),
 (960007, 'W118P', ARRAY['W118P'], '{"id": "x"}'),
 (960011, 'W118Q', ARRAY['W118Q'], '{"id": 11}'),
 (960012, 'W118Q', ARRAY['W118Q'], '{"id": 12}'),
 (960013, 'W118Q', ARRAY['W118Q'], '{"id": 13}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (960101, 960001, 960002, 'W118K'), (960102, 960001, 960002, 'W118K'),
 (960103, 960001, 960003, 'W118K'),
 (960104, 960002, 960004, 'W118K'), (960105, 960003, 960004, 'W118K'),
 (960106, 960002, 960003, 'W118K'), (960107, 960003, 960005, 'W118K'),
 (960108, 960002, 960006, 'W118K'), (960109, 960002, 960007, 'W118K'),
 (960201, 960011, 960012, 'W118QK'), (960202, 960012, 960013, 'W118QK');
SELECT pdb_store_register_hot_property('id', 'W118P');
SELECT public.test_store_build() AS cp106_built;
CREATE TEMP TABLE cp106 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp106_shapes (nm text, q text);
INSERT INTO cp106_shapes VALUES
 ('main',      'MATCH (p:W118P {id: 1})-[:W118K]-(f)-[:W118K]-(fof) WHERE NOT (p)-[:W118K]-(fof) AND fof.id <> 1 RETURN count(DISTINCT fof) AS n'),
 ('labeled',   'MATCH (p:W118P {id: 1})-[:W118K]-(f)-[:W118K]-(fof:W118P) WHERE NOT (p)-[:W118K]-(fof) AND fof.id <> 1 RETURN count(DISTINCT fof) AS n'),
 ('q_dec',     'MATCH (p:W118Q {id: 11})-[:W118QK]-(f)-[:W118QK]-(fof) WHERE NOT (p)-[:W118QK]-(fof) AND fof.id <> 11 RETURN count(DISTINCT fof) AS n'),
 ('no_anchor', 'MATCH (p:W118P {id: 999})-[:W118K]-(f)-[:W118K]-(fof) WHERE NOT (p)-[:W118K]-(fof) AND fof.id <> 999 RETURN count(DISTINCT fof) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp106_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp106 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp106 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp106 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp106 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp106 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp106_shapes x ORDER BY nm;
-- The walk answers main (one hit), with one batch for the values the
-- hot property cannot hold; the shape without a registered hot
-- property declines and leaves the counter UNMOVED; the walk also
-- answers the anchor that matches nothing (a second hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp106_r1 FROM pdb_cypher((SELECT q FROM cp106_shapes WHERE nm = 'main')) r;
SELECT pdb_fof_anti_count_hits() AS cp106_hits;
SELECT count(*) AS cp106_r2 FROM pdb_cypher((SELECT q FROM cp106_shapes WHERE nm = 'q_dec')) r;
SELECT pdb_fof_anti_count_hits() AS cp106_dec_hits;
SELECT count(*) AS cp106_r3 FROM pdb_cypher((SELECT q FROM cp106_shapes WHERE nm = 'no_anchor')) r;
SELECT pdb_fof_anti_count_hits() AS cp106_noanch_hits;
-- A node written away from the walk makes the node epoch stale, but the
-- count still answers.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (911899, 'W118P', ARRAY['W118P'], '{"id": 999}');
SELECT live = built AS w214_cp106_epoch_fresh FROM pdb_store_node_epoch;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS w214_cp106_rows FROM pdb_cypher((SELECT q FROM cp106_shapes WHERE nm = 'main')) r;
SELECT pdb_fof_anti_count_hits() AS w214_cp106_stale_write_hits;
-- An edge written AT the walk (p-c2, held only in the delta): p is a
-- touched node, so the count reads its neighbours through the view and
-- answers (the counter moves); the query without the fast path agrees.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (960110, 960001, 960005, 'W118K');
SELECT pdb_gai_stats_reset();
SELECT r FROM pdb_cypher((SELECT q FROM cp106_shapes WHERE nm = 'main')) r;
SELECT pdb_fof_anti_count_hits() AS w221_cp106_edge_write_hits;
SET plexaridb.count_store_paths = off;
SELECT r FROM pdb_cypher((SELECT q FROM cp106_shapes WHERE nm = 'main')) r;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped; hot registration too)
DROP TABLE cp106, cp106_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W118K','W118QK');
DELETE FROM pdb_nodes WHERE node_type IN ('W118P','W118Q');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W118P';
SELECT public.test_store_build() IS NOT NULL AS cp106_cleanup_rebuild;

-- ============================================================================
-- Group keys that are a bare variable without an alias land where
-- their consumer reads them.  Consumers of the aggregate's output read
-- POSITIONALLY, so the pushdowns write each group key both to its
-- positional slot and to the slot of the variable it resolves to;
-- written only to the variable's slot, `RETURN m, count(d)` would lose
-- the node whenever slot 0 stayed empty (the {"m": null} the top-N
-- section above guards against).
--   W120Q a(201)-[:W120K]->m1(202); m1-[:W120G]->d1(211), d2(212);
--   m2(203)-[:W120G]->d1.  The anchored spelling puts m at a NON-ZERO
--   variable slot (variables a, m, d), the case that shows the mistake.
-- The expected values, which Neo4j also returns: unal_agg one row (the
-- whole m1, 2); the top-N and degree pair (m1,2),(m2,1), whole nodes in
-- both modes.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W120K','W120G');
DELETE FROM pdb_nodes WHERE node_type IN ('W120Q','W120D');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (958201, 'W120Q', ARRAY['W120Q'], '{"id": 201}'),
 (958202, 'W120Q', ARRAY['W120Q'], '{"id": 202}'),
 (958203, 'W120Q', ARRAY['W120Q'], '{"id": 203}'),
 (958211, 'W120D', ARRAY['W120D'], '{"id": 211}'),
 (958212, 'W120D', ARRAY['W120D'], '{"id": 212}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (958301, 958201, 958202, 'W120K'),
 (958401, 958202, 958211, 'W120G'), (958402, 958202, 958212, 'W120G'),
 (958403, 958203, 958211, 'W120G');
SELECT public.test_store_build() AS cp107_built;
CREATE TEMP TABLE cp107 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp107_shapes (nm text, q text);
INSERT INTO cp107_shapes VALUES
 ('unal_agg',   'MATCH (a:W120Q {id: 201})-[:W120K*1..1]-(m:W120Q)-[:W120G]->(d) RETURN m, count(d) AS n'),
 ('alias_agg',  'MATCH (a:W120Q {id: 201})-[:W120K*1..1]-(m:W120Q)-[:W120G]->(d) RETURN m AS grp, count(d) AS n'),
 ('unal_topn',  'MATCH (m:W120Q)-[:W120G]->(d) RETURN m, count(d) AS n ORDER BY n DESC LIMIT 2'),
 ('row_twin',   'MATCH (a:W120Q {id: 201})-[:W120K*1..1]-(m:W120Q)-[:W120G]->(d) WITH m, count(d) AS n RETURN m, n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp107_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp107 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT count(*) FROM cp107 o WHERE o.nm = x.nm AND mode = 'on')  AS n_on,
       (SELECT count(*) FROM cp107 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM cp107 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp107 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp107_shapes x ORDER BY nm;
-- Print the values: the spellings without an alias, with one, and
-- through WITH all carry the WHOLE node.
SELECT r FROM cp107 WHERE nm = 'unal_agg'  AND mode = 'off';
SELECT r FROM cp107 WHERE nm = 'alias_agg' AND mode = 'off';
SELECT r FROM cp107 WHERE nm = 'unal_topn' AND mode = 'off' ORDER BY r;
SELECT r FROM cp107 WHERE nm = 'unal_topn' AND mode = 'on'  ORDER BY r;
SELECT r FROM cp107 WHERE nm = 'row_twin'  AND mode = 'on';
-- Cleanup (scoped)
DROP TABLE cp107, cp107_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W120K','W120G');
DELETE FROM pdb_nodes WHERE node_type IN ('W120Q','W120D');
SELECT public.test_store_build() IS NOT NULL AS cp107_cleanup_rebuild;

-- ============================================================================
-- Every quantifier spelling reaches the predicated walk.  ANY, NONE and
-- SINGLE use the same walk as ALL, which classifies edges: one strict
-- SQL statement per class marks each candidate edge strictly true or
-- strictly false (neither means null), and the quantifiers differ only
-- in how the walk uses the marks.  The traps: at a minimum length of 0
-- the empty list's answer differs per quantifier (all([]) and none([])
-- are true, any([]) and single([]) false); a SELF-LOOP is a real second
-- hop for ANY and SINGLE (the loop edge supplies the true element a
-- direct edge lacks, both at the anchor and at a middle node whose only
-- such route is its own loop); a trail returns to the anchor only
-- through a DISTINCT arriving edge that satisfies the quantifier (a
-- true+false parallel pair returns for ANY and SINGLE, a true+true pair
-- for ALL and ANY but not SINGLE, and never for NONE); null properties
-- and strings compared with numbers classify as null, which rules a
-- path out for SINGLE but only fails to supply a true element for ANY.
--   Data (W121K undirected, anchor a=1): a-2{w:5}, 2-3{w:5.0},
--   a-4{w:1}, 4-5{w:5}, 4-4{w:9} (a loop on a middle node), 2-6{w:"5"},
--   a-7 twice {w:5},{w:4}, a-8{}, a-11{w:"zzz"}, a-a{w:5} (a true loop
--   on the anchor); b=20: b-21{w:1}, b-b{w:2} (a false loop on the
--   anchor), 21-22{}, 21-21{w:7} (21's only true element is its own
--   loop: it counts for ANY and SINGLE only through [false, loop true]).
--   W121L directed: c=30 ->31{w:5} ->32{w:1}, 32->c{w:5}.
--   W121K pairs: d=40 =41 {w:5}+{w:1} (T+F), e=50 =51 {w:5}+{w:6}
--   (T+T).  W121M: a-12{w:4} (a second edge type, for the untyped walk).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W121K','W121L','W121M');
DELETE FROM pdb_nodes WHERE node_type = 'W121P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 957000+g, 'W121P', ARRAY['W121P'], jsonb_build_object('id', g)
FROM unnest(ARRAY[1,2,3,4,5,6,7,8,11,12,20,21,22,30,31,32,40,41,50,51]) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (957101, 957001, 957002, 'W121K', '{"w": 5}'),
 (957102, 957002, 957003, 'W121K', '{"w": 5.0}'),
 (957103, 957001, 957004, 'W121K', '{"w": 1}'),
 (957104, 957004, 957005, 'W121K', '{"w": 5}'),
 (957105, 957004, 957004, 'W121K', '{"w": 9}'),
 (957106, 957002, 957006, 'W121K', '{"w": "5"}'),
 (957107, 957001, 957007, 'W121K', '{"w": 5}'),
 (957108, 957001, 957007, 'W121K', '{"w": 4}'),
 (957109, 957001, 957008, 'W121K', '{}'),
 (957110, 957001, 957011, 'W121K', '{"w": "zzz"}'),
 (957111, 957001, 957001, 'W121K', '{"w": 5}'),
 (957120, 957020, 957021, 'W121K', '{"w": 1}'),
 (957121, 957020, 957020, 'W121K', '{"w": 2}'),
 (957122, 957021, 957022, 'W121K', '{}'),
 (957123, 957021, 957021, 'W121K', '{"w": 7}'),
 (957130, 957030, 957031, 'W121L', '{"w": 5}'),
 (957131, 957031, 957032, 'W121L', '{"w": 1}'),
 (957132, 957032, 957030, 'W121L', '{"w": 5}'),
 (957140, 957040, 957041, 'W121K', '{"w": 5}'),
 (957141, 957040, 957041, 'W121K', '{"w": 1}'),
 (957150, 957050, 957051, 'W121K', '{"w": 5}'),
 (957151, 957050, 957051, 'W121K', '{"w": 6}'),
 (957160, 957001, 957012, 'W121M', '{"w": 4}');
SELECT public.test_store_build() AS cp108_built;
CREATE TEMP TABLE cp108 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp108_shapes (nm text, q text);
INSERT INTO cp108_shapes
SELECT qq || '_' || sh.suf,
       replace(sh.tpl, 'QQ', qq)
FROM unnest(ARRAY['all','any','none','single']) qq,
     (VALUES
      ('core12', 'MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE QQ(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
      ('core11', 'MATCH (m:W121P {id: 1})-[r:W121K*1..1]-(f) WHERE QQ(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
      ('core02', 'MATCH (m:W121P {id: 1})-[r:W121K*0..2]-(f) WHERE QQ(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
      ('floop12', 'MATCH (m:W121P {id: 20})-[r:W121K*1..2]-(f) WHERE QQ(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
      ('dirout', 'MATCH (m:W121P {id: 30})-[r:W121L*1..2]->(f) WHERE QQ(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
      ('dirin', 'MATCH (m:W121P {id: 30})<-[r:W121L*1..2]-(f) WHERE QQ(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
      ('re_tf', 'MATCH (m:W121P {id: 40})-[r:W121K*1..2]-(f) WHERE QQ(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
      ('re_tt', 'MATCH (m:W121P {id: 50})-[r:W121K*1..2]-(f) WHERE QQ(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n')
     ) sh(suf, tpl);
INSERT INTO cp108_shapes VALUES
 ('any_untyped', 'MATCH (m:W121P {id: 1})-[r*1..2]-(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('none_notnull', 'MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE none(x IN r WHERE x.w IS NOT NULL) RETURN count(DISTINCT f) AS n'),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_any13', 'MATCH (m:W121P {id: 1})-[r:W121K*1..3]-(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('dec_any_nondist', 'MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(f) AS n'),
 ('dec_none_arith', 'MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE none(x IN r WHERE x.w + 1 > 4) RETURN count(DISTINCT f) AS n'),
 ('dec_any_outer', 'MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE any(x IN r WHERE x.w > m.id) RETURN count(DISTINCT f) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp108_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp108 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp108 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp108 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp108 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp108 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp108_shapes x ORDER BY nm COLLATE "C";
-- Each quantifier is answered by the walk (one hit each).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp108_any_rows FROM pdb_cypher($Q$MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp108_any_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp108_none_rows FROM pdb_cypher($Q$MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE none(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp108_none_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp108_single_rows FROM pdb_cypher($Q$MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE single(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp108_single_hits;
-- A bare property is not a predicate: the numbers under x.w raise the
-- type error, with the walk on or off.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp108_dec_rows FROM pdb_cypher($Q$MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE single(x IN r WHERE x.w) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp108_dec_hits;
SET plexaridb.count_store_paths = off;
SELECT count(*) AS cp108_dec_rows_off FROM pdb_cypher($Q$MATCH (m:W121P {id: 1})-[r:W121K*1..2]-(f) WHERE single(x IN r WHERE x.w) RETURN count(DISTINCT f) AS n$Q$) r;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped)
DROP TABLE cp108, cp108_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W121K','W121L','W121M');
DELETE FROM pdb_nodes WHERE node_type = 'W121P';
SELECT public.test_store_build() IS NOT NULL AS cp108_cleanup_rebuild;

-- ============================================================================
-- Grouped degree top-k works on integers.  Three shortcuts: the pairs
-- carry the walk's node index; a small LIMIT SELECTS the top rows
-- instead of sorting every group; and a hot property whose values the
-- build PROVED unique answers a top-k with no hash of groups at all.
-- The traps: a DUPLICATE key value must still SUM across sources and
-- displace rows from the top-k (the pass without the hash must not run:
-- its proof of uniqueness is per property, and W122D's fails); a row
-- whose value the hot property cannot hold (a string or a missing key
-- under a proven-unique integer property) must hand the pass without
-- the hash over to the usual tiers part-way (uniqueness covers only the
-- integer values, so the proof can hold while such rows exist); count
-- ties break by the key's ORDER BY in BOTH directions; shapes without a
-- LIMIT, or with a LIMIT past the row count, keep the full sort; the
-- distinct-count decline of the grouped distinct section above stays as
-- it is.  The comparison is the tripwire: a fast path that runs where
-- it should not emits per-source rows where counting from rows sums
-- them ([7,3] vs [7,2],[7,1]).
--   Data: W122P (hot rank, UNIQUE): p1 r10 deg3, p2 r20 deg3 (the
--   tie), p3 r5 deg2, p4 r30 deg1, p5 r40 deg0 (no row).
--   W122D (hot grp, DUPLICATE): d1 g7 deg2, d2 g7 deg1, d3 g9
--   deg1.  W122S (hot rk, unique among its integers): s1 rk1 deg2,
--   s2 rk="x" deg1, s3 missing deg1.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W122K';
DELETE FROM pdb_nodes WHERE node_type IN ('W122P','W122D','W122S','W122M');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W122P','W122D','W122S');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (956001,'W122P',ARRAY['W122P'],'{"rank":10}'),
 (956002,'W122P',ARRAY['W122P'],'{"rank":20}'),
 (956003,'W122P',ARRAY['W122P'],'{"rank":5}'),
 (956004,'W122P',ARRAY['W122P'],'{"rank":30}'),
 (956005,'W122P',ARRAY['W122P'],'{"rank":40}'),
 (956021,'W122D',ARRAY['W122D'],'{"grp":7}'),
 (956022,'W122D',ARRAY['W122D'],'{"grp":7}'),
 (956023,'W122D',ARRAY['W122D'],'{"grp":9}'),
 (956041,'W122S',ARRAY['W122S'],'{"rk":1}'),
 (956042,'W122S',ARRAY['W122S'],'{"rk":"x"}'),
 (956043,'W122S',ARRAY['W122S'],'{}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 956100+g, 'W122M', ARRAY['W122M'], '{}'::jsonb FROM generate_series(1,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (956201, 956101, 956001, 'W122K'), (956202, 956102, 956001, 'W122K'),
 (956203, 956103, 956001, 'W122K'),
 (956204, 956101, 956002, 'W122K'), (956205, 956102, 956002, 'W122K'),
 (956206, 956103, 956002, 'W122K'),
 (956207, 956104, 956003, 'W122K'), (956208, 956105, 956003, 'W122K'),
 (956209, 956106, 956004, 'W122K'),
 (956211, 956101, 956021, 'W122K'), (956212, 956102, 956021, 'W122K'),
 (956213, 956103, 956022, 'W122K'),
 (956214, 956104, 956023, 'W122K'),
 (956221, 956101, 956041, 'W122K'), (956222, 956102, 956041, 'W122K'),
 (956223, 956103, 956042, 'W122K'),
 (956224, 956104, 956043, 'W122K');
SELECT pdb_store_register_hot_property('rank','W122P');
SELECT pdb_store_register_hot_property('grp','W122D');
SELECT pdb_store_register_hot_property('rk','W122S');
SELECT public.test_store_build() AS cp109_built;
CREATE TEMP TABLE cp109 (nm text, mode text, ord bigint, r jsonb);
CREATE TEMP TABLE cp109_shapes (nm text, q text);
INSERT INTO cp109_shapes VALUES
 ('a_topk',      'MATCH (d:W122P)<-[:W122K]-(m) RETURN d.rank AS r, count(m) AS n ORDER BY n DESC, r ASC LIMIT 2'),
 ('a_topk_kdesc','MATCH (d:W122P)<-[:W122K]-(m) RETURN d.rank AS r, count(m) AS n ORDER BY n DESC, r DESC LIMIT 2'),
 ('a_asc',       'MATCH (d:W122P)<-[:W122K]-(m) RETURN d.rank AS r, count(m) AS n ORDER BY n ASC, r ASC LIMIT 2'),
 ('a_all',       'MATCH (d:W122P)<-[:W122K]-(m) RETURN d.rank AS r, count(m) AS n ORDER BY n DESC, r ASC'),
 ('a_biglimit',  'MATCH (d:W122P)<-[:W122K]-(m) RETURN d.rank AS r, count(m) AS n ORDER BY n DESC, r ASC LIMIT 99'),
 ('b_dupsum',    'MATCH (d:W122D)<-[:W122K]-(m) RETURN d.grp AS g, count(m) AS n ORDER BY n DESC, g ASC LIMIT 2'),
 ('s_sentinel',  'MATCH (d:W122S)<-[:W122K]-(m) RETURN d.rk AS k, count(m) AS n ORDER BY n DESC, toString(k) ASC LIMIT 3'),
 ('a_distinct',  'MATCH (d:W122P)<-[:W122K]-(m) RETURN d.rank AS r, count(DISTINCT m) AS n ORDER BY n DESC, r ASC LIMIT 2');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp109_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp109
        SELECT nm, md, row_number() OVER (), r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
-- The ordered rows must be IDENTICAL on and off, position by position.
SELECT nm,
       (SELECT count(*) FROM cp109 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM (SELECT ord, r FROM cp109 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT ord, r FROM cp109 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT ord, r FROM cp109 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT ord, r FROM cp109 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM cp109_shapes x ORDER BY nm;
-- Print the rows: ties break on the key, duplicates sum, and W122S
-- emits the string group and the null group.
SELECT ord, r FROM cp109 WHERE nm = 'a_topk' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp109 WHERE nm = 'a_topk_kdesc' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp109 WHERE nm = 'b_dupsum' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp109 WHERE nm = 's_sentinel' AND mode = 'on' ORDER BY ord;
-- The walk answers the unique and the duplicate labels.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp109_uni_rows FROM pdb_cypher($Q$MATCH (d:W122P)<-[:W122K]-(m) RETURN d.rank AS r, count(m) AS n ORDER BY n DESC, r ASC LIMIT 2$Q$) r;
SELECT pdb_count_store_hits() AS cp109_uni_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp109_dup_rows FROM pdb_cypher($Q$MATCH (d:W122D)<-[:W122K]-(m) RETURN d.grp AS g, count(m) AS n ORDER BY n DESC, g ASC LIMIT 2$Q$) r;
SELECT pdb_count_store_hits() AS cp109_dup_hits;
-- Cleanup (scoped; hot registration too)
DROP TABLE cp109, cp109_shapes;
DELETE FROM pdb_edges WHERE edge_type = 'W122K';
DELETE FROM pdb_nodes WHERE node_type IN ('W122P','W122D','W122S','W122M');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W122P','W122D','W122S');
SELECT public.test_store_build() IS NOT NULL AS cp109_cleanup_rebuild;

-- ============================================================================
-- The degree top-k grouped by node SELECTS instead of sorting.  The
-- pushdown emits a SUPERSET (the k best by value plus every row tied
-- with the kth; the plan's Sort and Limit above finish the job, and the
-- rows are not marked as already sorted), so the checks split by what
-- Cypher makes deterministic.  A LIMIT that lands INSIDE a run of tied
-- values fixes the row COUNT and the MULTISET of count values but not
-- which tied node is chosen (on, off and counting from rows are all
-- free to differ), so tie_cut checks counts and count multisets only; a
-- LIMIT that lands past the tied group fixes the whole row SET;
-- ascending, distinct (parallel edges: degree 2, distinct degree 1) and
-- LIMIT-past-the-end shapes check whole sets too.
--   Data (W123D <- W123K - W123M): t1 deg5, t2/t3/t4 deg3 (the tie), t5
--   deg2 through a parallel pair from one W123M node (distinct degree
--   1), t6 deg1.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W123K';
DELETE FROM pdb_nodes WHERE node_type IN ('W123D','W123M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 955000+g, 'W123D', ARRAY['W123D'], jsonb_build_object('t', g) FROM generate_series(1,6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 955100+g, 'W123M', ARRAY['W123M'], '{}'::jsonb FROM generate_series(1,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (955201, 955101, 955001, 'W123K'), (955202, 955102, 955001, 'W123K'),
 (955203, 955103, 955001, 'W123K'), (955204, 955104, 955001, 'W123K'),
 (955205, 955105, 955001, 'W123K'),
 (955206, 955101, 955002, 'W123K'), (955207, 955102, 955002, 'W123K'),
 (955208, 955103, 955002, 'W123K'),
 (955209, 955102, 955003, 'W123K'), (955210, 955103, 955003, 'W123K'),
 (955211, 955104, 955003, 'W123K'),
 (955212, 955104, 955004, 'W123K'), (955213, 955105, 955004, 'W123K'),
 (955214, 955106, 955004, 'W123K'),
 (955215, 955106, 955005, 'W123K'), (955216, 955106, 955005, 'W123K'),
 (955217, 955101, 955006, 'W123K');
SELECT public.test_store_build() AS cp110_built;
CREATE TEMP TABLE cp110 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp110_shapes (nm text, q text);
INSERT INTO cp110_shapes VALUES
 ('tie_cut',    'MATCH (d:W123D)<-[:W123K]-(m) RETURN d, count(m) AS n ORDER BY n DESC LIMIT 3'),
 ('tie_within', 'MATCH (d:W123D)<-[:W123K]-(m) RETURN d, count(m) AS n ORDER BY n DESC LIMIT 5'),
 ('asc',        'MATCH (d:W123D)<-[:W123K]-(m) RETURN d, count(m) AS n ORDER BY n ASC LIMIT 2'),
 ('adist',      'MATCH (d:W123D)<-[:W123K]-(m) RETURN d, count(DISTINCT m) AS n ORDER BY n ASC LIMIT 2'),
 ('biglimit',   'MATCH (d:W123D)<-[:W123K]-(m) RETURN d, count(m) AS n ORDER BY n DESC LIMIT 99');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp110_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp110 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
-- For every shape, the row counts are equal and the multisets of count
-- values identical.
SELECT nm,
       (SELECT count(*) FROM cp110 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp110 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r->'n' AS v FROM cp110 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r->'n' FROM cp110 f WHERE f.nm = x.nm AND mode = 'off') d) AS nvals_only_on
FROM cp110_shapes x ORDER BY nm;
-- For the deterministic shapes (the LIMIT never cuts inside a run of
-- tied values), the multisets of whole rows are identical.
SELECT nm,
       (SELECT count(*) FROM (SELECT r FROM cp110 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp110 f WHERE f.nm = x.nm AND mode = 'off') d) AS rows_only_on,
       (SELECT count(*) FROM (SELECT r FROM cp110 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT r FROM cp110 o WHERE o.nm = x.nm AND mode = 'on') d) AS rows_only_off
FROM cp110_shapes x WHERE nm IN ('tie_within','asc','adist','biglimit') ORDER BY nm;
-- Print the count multisets.
SELECT nm, array_agg(v ORDER BY v) AS nvals FROM (
  SELECT nm, (r->>'n')::int AS v FROM cp110 WHERE mode = 'on') s
GROUP BY nm ORDER BY nm;
-- The top-k records one hit.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp110_rows FROM pdb_cypher($Q$MATCH (d:W123D)<-[:W123K]-(m) RETURN d, count(m) AS n ORDER BY n DESC LIMIT 3$Q$) r;
SELECT pdb_count_store_hits() AS cp110_hits;
-- Cleanup (scoped)
DROP TABLE cp110, cp110_shapes;
DELETE FROM pdb_edges WHERE edge_type = 'W123K';
DELETE FROM pdb_nodes WHERE node_type IN ('W123D','W123M');
SELECT public.test_store_build() IS NOT NULL AS cp110_cleanup_rebuild;

-- ============================================================================
-- id(src) group keys reach the degree tier.  This is the cheapest key:
-- the walk holds every pair's id, so the pushdown grouped by node
-- answers with no SQL to fetch nodes and emits the key as the id
-- itself.  Unlike a whole-node key, an id key gives ties a TOTAL order:
-- ORDER BY n DESC, k ASC is deterministic through a tie and checks whole
-- rows (the id VALUES are checked against counting from rows only;
-- Neo4j's id() has its own internal values, so against Neo4j only the
-- count multisets compare).  A tie under ORDER BY n alone stays
-- nondeterministic and checks counts and the multiset, as in the
-- section above.
--   Data (W124D <- W124K - W124M, the degree shape of the section
--   above): t1 deg5, t2/t3/t4 deg3, t5 deg2 through a parallel pair
--   (distinct degree 1), t6 deg1.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W124K';
DELETE FROM pdb_nodes WHERE node_type IN ('W124D','W124M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 954000+g, 'W124D', ARRAY['W124D'], jsonb_build_object('t', g) FROM generate_series(1,6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 954100+g, 'W124M', ARRAY['W124M'], '{}'::jsonb FROM generate_series(1,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (954201, 954101, 954001, 'W124K'), (954202, 954102, 954001, 'W124K'),
 (954203, 954103, 954001, 'W124K'), (954204, 954104, 954001, 'W124K'),
 (954205, 954105, 954001, 'W124K'),
 (954206, 954101, 954002, 'W124K'), (954207, 954102, 954002, 'W124K'),
 (954208, 954103, 954002, 'W124K'),
 (954209, 954102, 954003, 'W124K'), (954210, 954103, 954003, 'W124K'),
 (954211, 954104, 954003, 'W124K'),
 (954212, 954104, 954004, 'W124K'), (954213, 954105, 954004, 'W124K'),
 (954214, 954106, 954004, 'W124K'),
 (954215, 954106, 954005, 'W124K'), (954216, 954106, 954005, 'W124K'),
 (954217, 954101, 954006, 'W124K');
SELECT public.test_store_build() AS cp111_built;
CREATE TEMP TABLE cp111 (nm text, mode text, ord bigint, r jsonb);
CREATE TEMP TABLE cp111_shapes (nm text, q text, det boolean);
INSERT INTO cp111_shapes VALUES
 ('det_tie',   'MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d) AS k, count(m) AS n ORDER BY n DESC, k ASC LIMIT 3', true),
 ('det_alias', 'MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d) AS fid, count(m) AS cnt ORDER BY cnt DESC, fid DESC LIMIT 4', true),
 ('det_asc',   'MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d) AS k, count(m) AS n ORDER BY n ASC, k ASC LIMIT 2', true),
 ('det_dist',  'MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d) AS k, count(DISTINCT m) AS n ORDER BY n ASC, k ASC LIMIT 2', true),
 ('det_big',   'MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d) AS k, count(m) AS n ORDER BY n DESC, k ASC LIMIT 99', true),
 ('nondet_tie','MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d) AS k, count(m) AS n ORDER BY n DESC LIMIT 3', false),
 ('det_unaliased', 'MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d), count(m) AS n ORDER BY n DESC, id(d) ASC LIMIT 3', true),
 ('with_input','MATCH (d:W124D) WITH d ORDER BY d.t LIMIT 6 MATCH (d)<-[:W124K]-(m) RETURN id(d) AS k, count(m) AS n ORDER BY n DESC, k ASC LIMIT 3', true),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_id_dst','MATCH (d:W124D)<-[:W124K]-(m) RETURN id(m) AS k, count(d) AS n ORDER BY n DESC, k ASC LIMIT 3', true),
 ('dec_id_two','MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d) + 0 AS k, count(m) AS n ORDER BY n DESC, k ASC LIMIT 3', true);
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp111_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp111
        SELECT nm, md, row_number() OVER (), r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
-- Deterministic shapes: the ordered rows must be IDENTICAL on and off,
-- position by position; the nondeterministic tie: counts and the
-- multiset of n only.
SELECT nm,
       (SELECT count(*) FROM cp111 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM cp111 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       CASE WHEN x.det THEN
         (SELECT count(*) FROM (SELECT ord, r FROM cp111 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT ord, r FROM cp111 f WHERE f.nm = x.nm AND mode = 'off') d)
       ELSE
         (SELECT count(*) FROM (SELECT r->'n' FROM cp111 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r->'n' FROM cp111 f WHERE f.nm = x.nm AND mode = 'off') d)
       END AS only_on
FROM cp111_shapes x ORDER BY nm;
-- Print the deterministic tie rows: the k ASC tiebreak picks exact ids
-- through the 3/3/3 tie.
SELECT ord, r FROM cp111 WHERE nm = 'det_tie' AND mode = 'on' ORDER BY ord;
SELECT ord, r FROM cp111 WHERE nm = 'det_dist' AND mode = 'on' ORDER BY ord;
-- The id key answers (one hit); a key on the destination's id declines
-- (no hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp111_rows FROM pdb_cypher($Q$MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d) AS k, count(m) AS n ORDER BY n DESC, k ASC LIMIT 3$Q$) r;
SELECT pdb_count_store_hits() AS cp111_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp111_dec_rows FROM pdb_cypher($Q$MATCH (d:W124D)<-[:W124K]-(m) RETURN id(m) AS k, count(d) AS n ORDER BY n DESC, k ASC LIMIT 3$Q$) r;
SELECT pdb_count_store_hits() AS cp111_dec_hits;
-- An unaliased ORDER BY term must be a REAL sort key.  Aggregate drops
-- the variables from before its projection, and `ORDER BY id(d)` over
-- `RETURN id(d), count(m) AS n` is neither an aggregate (the textual
-- match for aggregates skips it) nor an alias (alias substitution skips
-- it).  A key left at slot_index = -1 would not be dropped, since the
-- executor evaluates it ahead of the sort, but `id(d)` evaluated against
-- a compact aggregate row where `d` no longer exists would be null on
-- EVERY row.  A constant key orders nothing: ASC and DESC would return
-- identical output, and ties keep input order, so a LIMIT would take
-- whichever rows the scan reaches first.
--
-- The checks are against the CORRECT rows in both directions, not
-- against the two paths agreeing: the shapes above only compare on and
-- off with each other, and two paths agreeing on a wrong answer would
-- hide this.  A scan order that happens to match the key hides it too,
-- so the expected rows here do not rest on input order.
SET plexaridb.count_store_paths = off;
SELECT r FROM pdb_cypher($Q$MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d), count(m) AS n ORDER BY id(d) DESC$Q$) r;
SELECT r FROM pdb_cypher($Q$MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d), count(m) AS n ORDER BY id(d) ASC$Q$) r;
SELECT r FROM pdb_cypher($Q$MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d), count(m) AS n ORDER BY n DESC, id(d) ASC LIMIT 3$Q$) r;
SET plexaridb.count_store_paths = on;
SELECT r FROM pdb_cypher($Q$MATCH (d:W124D)<-[:W124K]-(m) RETURN id(d), count(m) AS n ORDER BY n DESC, id(d) ASC LIMIT 3$Q$) r;

-- Cleanup (scoped)
DROP TABLE cp111, cp111_shapes;
DELETE FROM pdb_edges WHERE edge_type = 'W124K';
DELETE FROM pdb_nodes WHERE node_type IN ('W124D','W124M');
SELECT public.test_store_build() IS NOT NULL AS cp111_cleanup_rebuild;

-- ============================================================================
-- The quantifier's edge classifier reads hot edge properties in C.
-- When every AND term is x.prop OP integer-literal on a registered hot
-- edge property, with clean values, of the walk's single edge type, one
-- C pass over the store's sorted (edge, value) pairs fills both class
-- hashes.  A missing value is Cypher null, whether the pair is absent
-- or carries the marker value (INT64_MIN): evaluating the marker as a
-- real value would class the edge FALSE and hand NONE a destination it
-- should not have.  Everything else, such as an unregistered edge type
-- or a float literal, keeps the SPI classifier, and the two must answer
-- identically.  A STRING value does NOT make the edge side decline:
-- unlike node columns, the build of the pairs maps values that are not
-- integers to the marker and still counts the property clean, so the C
-- pass answers and classes them null, exactly as Cypher's
-- ("x" > 3) = null.
--   Data: W126K (hot 'w'): a(1)-2{5}, 2-3{5}, a-4{1}, 4-5{5}, a-6{}
--   (the edge without a value), a-7 {5}+{4} (a parallel pair).
--   W126U (not registered): b(10)-11{5}, b-12{1}.  W126S (registered,
--   one STRING value): c(20)-21{"x"}, c-22{5}.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W126K','W126U','W126S');
DELETE FROM pdb_nodes WHERE node_type = 'W126P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type IN ('W126K','W126S');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 951000+g, 'W126P', ARRAY['W126P'], jsonb_build_object('id', g)
FROM unnest(ARRAY[1,2,3,4,5,6,7,10,11,12,20,21,22]) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (951101, 951001, 951002, 'W126K', '{"w": 5}'),
 (951102, 951002, 951003, 'W126K', '{"w": 5}'),
 (951103, 951001, 951004, 'W126K', '{"w": 1}'),
 (951104, 951004, 951005, 'W126K', '{"w": 5}'),
 (951105, 951001, 951006, 'W126K', '{}'),
 (951106, 951001, 951007, 'W126K', '{"w": 5}'),
 (951107, 951001, 951007, 'W126K', '{"w": 4}'),
 (951110, 951010, 951011, 'W126U', '{"w": 5}'),
 (951111, 951010, 951012, 'W126U', '{"w": 1}'),
 (951120, 951020, 951021, 'W126S', '{"w": "x"}'),
 (951121, 951020, 951022, 'W126S', '{"w": 5}');
SELECT pdb_store_register_hot_edge_property('w','W126K');
SELECT pdb_store_register_hot_edge_property('w','W126S');
SELECT public.test_store_build() AS cp112_built;
CREATE TEMP TABLE cp112 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp112_shapes (nm text, q text);
INSERT INTO cp112_shapes
SELECT qq || '_hot',
       'MATCH (m:W126P {id: 1})-[r:W126K*1..2]-(f) WHERE ' || qq || '(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'
FROM unnest(ARRAY['all','any','none','single']) qq;
INSERT INTO cp112_shapes VALUES
 ('all_and',   'MATCH (m:W126P {id: 1})-[r:W126K*1..2]-(f) WHERE all(x IN r WHERE x.w > 3 AND x.w < 6) RETURN count(DISTINCT f) AS n'),
 ('any_eq',    'MATCH (m:W126P {id: 1})-[r:W126K*1..2]-(f) WHERE any(x IN r WHERE x.w = 4) RETURN count(DISTINCT f) AS n'),
 ('all_unreg', 'MATCH (m:W126P {id: 10})-[r:W126U*1..2]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('all_str',   'MATCH (m:W126P {id: 20})-[r:W126S*1..2]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('all_float', 'MATCH (m:W126P {id: 1})-[r:W126K*1..2]-(f) WHERE all(x IN r WHERE x.w > 3.5) RETURN count(DISTINCT f) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp112_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp112 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp112 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp112 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp112 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp112 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp112_shapes x ORDER BY nm;
-- The C pass answers the hot shapes, INCLUDING the edge type with a
-- string value (classed null); the unregistered and float-literal shapes
-- keep the SPI classifier (the store still answers; the C-pass counter
-- stays at zero).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp112_hot_rows FROM pdb_cypher($Q$MATCH (m:W126P {id: 1})-[r:W126K*1..2]-(f) WHERE none(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_native_eclass_hits() AS cp112_hot_native, pdb_count_store_hits() AS cp112_hot_store;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp112_unreg_rows FROM pdb_cypher($Q$MATCH (m:W126P {id: 10})-[r:W126U*1..2]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_native_eclass_hits() AS cp112_unreg_native, pdb_count_store_hits() AS cp112_unreg_store;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp112_str_rows FROM pdb_cypher($Q$MATCH (m:W126P {id: 20})-[r:W126S*1..2]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_native_eclass_hits() AS cp112_str_native, pdb_count_store_hits() AS cp112_str_store;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp112_float_rows FROM pdb_cypher($Q$MATCH (m:W126P {id: 1})-[r:W126K*1..2]-(f) WHERE all(x IN r WHERE x.w > 3.5) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_native_eclass_hits() AS cp112_float_native, pdb_count_store_hits() AS cp112_float_store;
-- Cleanup (scoped; hot registration too)
DROP TABLE cp112, cp112_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W126K','W126U','W126S');
DELETE FROM pdb_nodes WHERE node_type = 'W126P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type IN ('W126K','W126S');
SELECT public.test_store_build() IS NOT NULL AS cp112_cleanup_rebuild;

-- ============================================================================
-- ALL and NONE windows deeper than two hops walk the classified
-- subgraph.  Destinations are plain reachability (a shortest path never
-- repeats a node); whether the ANCHOR counts is decided by an exact
-- search for closed trails.  Undirected: two distinct edges at the
-- anchor whose walks meet at depths d and d' with d+d'+3 <= K, a
-- parallel pair (length 2), or a self-loop (length 1); directed: a
-- reached node with a qualifying edge back into the anchor (length
-- d+2).  The depth checks: a triangle through the anchor counts it at
-- *1..3 but NOT at *1..2 (the parallel-pair rule sees a single edge at
-- the anchor); a 4-cycle of FALSE edges counts the anchor under NONE at
-- *1..4 but not *1..3; a dead-end neighbour never leads back.  ANY and
-- SINGLE deeper than two hops still decline (counted from rows, with
-- identical values).
--   A (W127K, anchor 1, predicate x.w > 3): 1-2{5}, 2-3{5}, 3-4{5} (4 is
--   reachable only at depth 3), 3-5{1} (a failing branch), a triangle
--   1-6{5}, 6-7{5}, 7-1{5}, and a dead end 1-8{5}.
--   B (anchor 10): 10=11 {5}+{5} (a parallel pair), a chain
--   10-12-13-14-15, all {5} (15 is reachable only at depth 4).
--   C (anchor 20): 20-20{5} (a true self-loop), and for NONE a 4-cycle
--   of false edges 20-21{1}, 21-22{1}, 22-23{1}, 23-20{1}.
--   D (W127L directed, anchor 30): 30->31{5}, 31->32{5}, 32->30{5} (an
--   outgoing 3-cycle); 33->30{5}, 34->33{5}, 30->34{5} (an incoming one).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W127K','W127L');
DELETE FROM pdb_nodes WHERE node_type = 'W127P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 950000+g, 'W127P', ARRAY['W127P'], jsonb_build_object('id', g)
FROM unnest(ARRAY[1,2,3,4,5,6,7,8,10,11,12,13,14,15,20,21,22,23,30,31,32,33,34]) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (950101, 950001, 950002, 'W127K', '{"w": 5}'),
 (950102, 950002, 950003, 'W127K', '{"w": 5}'),
 (950103, 950003, 950004, 'W127K', '{"w": 5}'),
 (950104, 950003, 950005, 'W127K', '{"w": 1}'),
 (950105, 950001, 950006, 'W127K', '{"w": 5}'),
 (950106, 950006, 950007, 'W127K', '{"w": 5}'),
 (950107, 950007, 950001, 'W127K', '{"w": 5}'),
 (950108, 950001, 950008, 'W127K', '{"w": 5}'),
 (950110, 950010, 950011, 'W127K', '{"w": 5}'),
 (950111, 950010, 950011, 'W127K', '{"w": 5}'),
 (950112, 950010, 950012, 'W127K', '{"w": 5}'),
 (950113, 950012, 950013, 'W127K', '{"w": 5}'),
 (950114, 950013, 950014, 'W127K', '{"w": 5}'),
 (950115, 950014, 950015, 'W127K', '{"w": 5}'),
 (950120, 950020, 950020, 'W127K', '{"w": 5}'),
 (950121, 950020, 950021, 'W127K', '{"w": 1}'),
 (950122, 950021, 950022, 'W127K', '{"w": 1}'),
 (950123, 950022, 950023, 'W127K', '{"w": 1}'),
 (950124, 950023, 950020, 'W127K', '{"w": 1}'),
 (950130, 950030, 950031, 'W127L', '{"w": 5}'),
 (950131, 950031, 950032, 'W127L', '{"w": 5}'),
 (950132, 950032, 950030, 'W127L', '{"w": 5}'),
 (950133, 950033, 950030, 'W127L', '{"w": 5}'),
 (950134, 950034, 950033, 'W127L', '{"w": 5}'),
 (950135, 950030, 950034, 'W127L', '{"w": 5}');
SELECT public.test_store_build() AS cp113_built;
CREATE TEMP TABLE cp113 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp113_shapes (nm text, q text);
INSERT INTO cp113_shapes VALUES
 ('a_all_12',  'MATCH (m:W127P {id: 1})-[r:W127K*1..2]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('a_all_13',  'MATCH (m:W127P {id: 1})-[r:W127K*1..3]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('a_all_14',  'MATCH (m:W127P {id: 1})-[r:W127K*1..4]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('a_none_13', 'MATCH (m:W127P {id: 1})-[r:W127K*1..3]-(f) WHERE none(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('b_all_12',  'MATCH (m:W127P {id: 10})-[r:W127K*1..2]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('b_all_13',  'MATCH (m:W127P {id: 10})-[r:W127K*1..3]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('b_all_14',  'MATCH (m:W127P {id: 10})-[r:W127K*1..4]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('c_all_13',  'MATCH (m:W127P {id: 20})-[r:W127K*1..3]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('c_none_13', 'MATCH (m:W127P {id: 20})-[r:W127K*1..3]-(f) WHERE none(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('c_none_14', 'MATCH (m:W127P {id: 20})-[r:W127K*1..4]-(f) WHERE none(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('d_out_12',  'MATCH (m:W127P {id: 30})-[r:W127L*1..2]->(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('d_out_13',  'MATCH (m:W127P {id: 30})-[r:W127L*1..3]->(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('d_in_13',   'MATCH (m:W127P {id: 30})<-[r:W127L*1..3]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 -- These shapes decline and run without the fast path; the values must still match.
 ('dec_any_13',    'MATCH (m:W127P {id: 1})-[r:W127K*1..3]-(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('dec_single_13', 'MATCH (m:W127P {id: 1})-[r:W127K*1..3]-(f) WHERE single(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp113_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp113 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp113 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp113 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp113 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp113 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp113_shapes x ORDER BY nm COLLATE "C";
-- The deep walk answers ALL (one hit); ANY at depth 3 declines (no hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp113_rows FROM pdb_cypher($Q$MATCH (m:W127P {id: 1})-[r:W127K*1..3]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp113_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp113_dec_rows FROM pdb_cypher($Q$MATCH (m:W127P {id: 1})-[r:W127K*1..3]-(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp113_dec_hits;
-- Cleanup (scoped)
DROP TABLE cp113, cp113_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W127K','W127L');
DELETE FROM pdb_nodes WHERE node_type = 'W127P';
SELECT public.test_store_build() IS NOT NULL AS cp113_cleanup_rebuild;

-- ============================================================================
-- An edge variable that is bound but never read does not make the
-- level-by-level tiers decline.  The planner proves an edge variable
-- unread (skip_edge_props: anonymous, or referenced nowhere above,
-- RETURN * included), and the deduplication proof trusts that; the
-- walk and fusion checks consult the same proof rather than whether the
-- variable is BOUND.  Checks: the spellings with an unread r answer
-- identically to the anonymous ones AND move the fast path's counter; a
-- spelling that READS r (an aggregate over it, a filter on size(r))
-- still declines (counter zero), with identical values counted from
-- rows.  A passthrough WITH r, f is NOT a read: dead-variable
-- elimination removes the identity projection and the planner's proof
-- then holds, so that spelling is answered too.
--   Data (W128K undirected, anchor 1): 1-2, 2-3, 3-4, 1-5, 5-6, 2-7;
--   W128H directed: 2->10, 3->11, 5->10 (the hop after the fused walk).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W128K','W128H');
DELETE FROM pdb_nodes WHERE node_type = 'W128P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 949000+g, 'W128P', ARRAY['W128P'], jsonb_build_object('id', g)
FROM unnest(ARRAY[1,2,3,4,5,6,7,10,11]) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (949101, 949001, 949002, 'W128K'), (949102, 949002, 949003, 'W128K'),
 (949103, 949003, 949004, 'W128K'), (949104, 949001, 949005, 'W128K'),
 (949105, 949005, 949006, 'W128K'), (949106, 949002, 949007, 'W128K'),
 (949201, 949002, 949010, 'W128H'), (949202, 949003, 949011, 'W128H'),
 (949203, 949005, 949010, 'W128H');
SELECT public.test_store_build() AS cp114_built;
CREATE TEMP TABLE cp114 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp114_shapes (nm text, q text);
INSERT INTO cp114_shapes VALUES
 ('anon_12',  'MATCH (m:W128P {id: 1})-[:W128K*1..2]-(f) RETURN count(DISTINCT f) AS n'),
 ('r_12',     'MATCH (m:W128P {id: 1})-[r:W128K*1..2]-(f) RETURN count(DISTINCT f) AS n'),
 ('anon_13',  'MATCH (m:W128P {id: 1})-[:W128K*1..3]-(f) RETURN count(DISTINCT f) AS n'),
 ('r_13',     'MATCH (m:W128P {id: 1})-[r:W128K*1..3]-(f) RETURN count(DISTINCT f) AS n'),
 ('anon_chain','MATCH (m:W128P {id: 1})-[:W128K*1..2]-(f)-[:W128H]->(t) RETURN count(DISTINCT t) AS n'),
 ('r_chain',  'MATCH (m:W128P {id: 1})-[r:W128K*1..2]-(f)-[:W128H]->(t) RETURN count(DISTINCT t) AS n'),
 -- r is read or passed through (the values must still match).
 ('with_pass',   'MATCH (m:W128P {id: 1})-[r:W128K*1..2]-(f) WITH r, f RETURN count(DISTINCT f) AS n'),
 ('read_agg',    'MATCH (m:W128P {id: 1})-[r:W128K*1..2]-(f) RETURN count(DISTINCT f) AS n, count(r) AS c'),
 ('read_filter', 'MATCH (m:W128P {id: 1})-[r:W128K*1..2]-(f) WHERE size(r) >= 1 RETURN count(DISTINCT f) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp114_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp114 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp114 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp114 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp114 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp114 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp114_shapes x ORDER BY nm;
-- An unread r is answered exactly as the anonymous spelling (one hit
-- each); a filter reading r declines (no hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp114_r_rows FROM pdb_cypher($Q$MATCH (m:W128P {id: 1})-[r:W128K*1..2]-(f) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp114_r_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp114_anon_rows FROM pdb_cypher($Q$MATCH (m:W128P {id: 1})-[:W128K*1..2]-(f) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp114_anon_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp114_read_rows FROM pdb_cypher($Q$MATCH (m:W128P {id: 1})-[r:W128K*1..2]-(f) WHERE size(r) >= 1 RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp114_read_hits;
-- Cleanup (scoped)
DROP TABLE cp114, cp114_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W128K','W128H');
DELETE FROM pdb_nodes WHERE node_type = 'W128P';
SELECT public.test_store_build() IS NOT NULL AS cp114_cleanup_rebuild;

-- ============================================================================
-- The deep walk classifies only edges to unvisited nodes; the search
-- for closed trails classifies its own.  The one shape that separates
-- the two: the anchor's ONLY closed trail runs through a CROSS edge
-- between two nodes both visited at depth 2, an edge the walk never
-- classifies, so the anchor counts if and only if the search, which
-- classifies edges as it needs them, finds it: a-b, a-c, b-x, c-y, x-y
-- is a 5-cycle, so *1..4 excludes the anchor and *1..5 includes it.
-- Both quantifier classes are checked (a true 5-cycle for ALL, a false
-- 5-cycle for NONE), on and off identical, with the values Neo4j
-- returns.
--   W129K (all {w:5}): 1-2, 1-3, 2-4, 3-5, 4-5.
--   W129F (all {w:1}): 10-11, 10-12, 11-13, 12-14, 13-14.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W129K','W129F');
DELETE FROM pdb_nodes WHERE node_type = 'W129P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 948000+g, 'W129P', ARRAY['W129P'], jsonb_build_object('id', g)
FROM unnest(ARRAY[1,2,3,4,5,10,11,12,13,14]) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (948101, 948001, 948002, 'W129K', '{"w": 5}'), (948102, 948001, 948003, 'W129K', '{"w": 5}'),
 (948103, 948002, 948004, 'W129K', '{"w": 5}'), (948104, 948003, 948005, 'W129K', '{"w": 5}'),
 (948105, 948004, 948005, 'W129K', '{"w": 5}'),
 (948111, 948010, 948011, 'W129F', '{"w": 1}'), (948112, 948010, 948012, 'W129F', '{"w": 1}'),
 (948113, 948011, 948013, 'W129F', '{"w": 1}'), (948114, 948012, 948014, 'W129F', '{"w": 1}'),
 (948115, 948013, 948014, 'W129F', '{"w": 1}');
SELECT public.test_store_build() AS cp115_built;
CREATE TEMP TABLE cp115 (nm text, mode text, r jsonb);
CREATE TEMP TABLE cp115_shapes (nm text, q text);
INSERT INTO cp115_shapes VALUES
 ('all_14',  'MATCH (m:W129P {id: 1})-[r:W129K*1..4]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('all_15',  'MATCH (m:W129P {id: 1})-[r:W129K*1..5]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('none_14', 'MATCH (m:W129P {id: 10})-[r:W129F*1..4]-(f) WHERE none(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n'),
 ('none_15', 'MATCH (m:W129P {id: 10})-[r:W129F*1..5]-(f) WHERE none(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM cp115_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO cp115 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM cp115 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM cp115 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM cp115 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM cp115 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM cp115_shapes x ORDER BY nm;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS cp115_rows FROM pdb_cypher($Q$MATCH (m:W129P {id: 1})-[r:W129K*1..5]-(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$) r;
SELECT pdb_count_store_hits() AS cp115_hits;
-- Cleanup (scoped)
DROP TABLE cp115, cp115_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W129K','W129F');
DELETE FROM pdb_nodes WHERE node_type = 'W129P';
SELECT public.test_store_build() IS NOT NULL AS cp115_cleanup_rebuild;

-- ============================================================================
-- Variable-length enumeration fails by refusing at the memory budget,
-- never at the allocator's limit.  Counting from rows builds arrays of
-- emitted paths, a depth-first search stack and path intermediates;
-- each doubling checks the memory budget first (PDB.Limit.Memory, with
-- the hint) and grows with the huge allocator within it, where a plain
-- repalloc would hit the allocator's 1 GB request limit near 2^27
-- emitted paths.  The data is a complete graph on 12 nodes: from one
-- node, trails of length 1..6 number in the hundreds of thousands, and
-- the arrays of emitted paths cross an 8 MB budget DURING the search,
-- before any row exists, so the refusal comes from the enumeration's
-- own check.  The same pattern at *1..4 completes under the default
-- budget with its exact count, which Neo4j also returns.
-- count_store_paths is off so the count is made from rows.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W130K';
DELETE FROM pdb_nodes WHERE node_type = 'W130P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 947000+g, 'W130P', ARRAY['W130P'], jsonb_build_object('id', g) FROM generate_series(1,12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 947100 + a*12 + b, 947000+a, 947000+b, 'W130K'
FROM generate_series(1,12) a, generate_series(1,12) b WHERE a < b;
SELECT public.test_store_build() AS cp116_built;
SET plexaridb.count_store_paths = off;
SET plexaridb.max_memory_mb = 8;
SELECT * FROM pdb_cypher('MATCH (a:W130P {id: 1})-[r:W130K*1..6]-(f) RETURN count(f) AS n');
RESET plexaridb.max_memory_mb;
SELECT * FROM pdb_cypher('MATCH (a:W130P {id: 1})-[r:W130K*1..4]-(f) RETURN count(f) AS n');
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W130K';
DELETE FROM pdb_nodes WHERE node_type = 'W130P';
SELECT public.test_store_build() IS NOT NULL AS cp116_cleanup_rebuild;

-- ============================================================================
-- A variable-length enumeration that cannot fit refuses BEFORE it
-- enumerates.  Counting from rows, the depth-first search (DFS) emits
-- one entry per trail.  The trails of the CSR's simple view (parallel
-- edges collapsed, self-loops dropped) are a subset with a closed form
-- to depth 4 over walk vectors, so their count is a proven floor on
-- what the search emits (exact when the view dropped nothing), and the
-- floor times the fixed bytes per path is a floor on what the memory
-- check will see.  pdb_varexpand_trail_floor exposes the estimator.
-- Neo4j returns the same DFS counts.  Where the simple view drops
-- nothing, the floor equals the DFS's per-depth counts (exact: true);
-- for the multigraph, and for the directed data read both ways, it
-- sits below them (exact: false).  The complete graph on 20 nodes
-- refuses before the search under an 8 MB budget, with the floor in
-- the message, the same number the run under the default budget then
-- emits exactly.  count_store_paths is off so the count is made from
-- rows.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W131T', 'W131M', 'W131D', 'W131K');
DELETE FROM pdb_nodes WHERE node_type IN ('W131Tri', 'W131Multi', 'W131Dir', 'W131K');
-- Undirected simple: a triangle a-b-c with a pendant c-d and a 4-cycle a-e-f-g-a
-- (stored as a directed 3-cycle and 4-cycle, so the 'out'/'in' forms have
-- something to count too).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 946000+g, 'W131Tri', ARRAY['W131Tri'], jsonb_build_object('id', g) FROM generate_series(1,7) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (946101, 946001, 946002, 'W131T'), (946102, 946002, 946003, 'W131T'),
 (946103, 946003, 946001, 'W131T'), (946104, 946003, 946004, 'W131T'),
 (946105, 946001, 946005, 'W131T'), (946106, 946005, 946006, 'W131T'),
 (946107, 946006, 946007, 'W131T'), (946108, 946007, 946001, 'W131T');
-- Multigraph: two parallel a->b, a reverse b->a, a self-loop at c, a pendant.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 946010+g, 'W131Multi', ARRAY['W131Multi'], jsonb_build_object('id', g) FROM generate_series(1,4) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (946111, 946011, 946012, 'W131M'), (946112, 946011, 946012, 'W131M'),
 (946113, 946012, 946011, 'W131M'), (946114, 946012, 946013, 'W131M'),
 (946115, 946013, 946013, 'W131M'), (946116, 946013, 946014, 'W131M');
-- Directed simple: a 2-cycle at a, a 2-cycle at c, a directed triangle through a.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 946020+g, 'W131Dir', ARRAY['W131Dir'], jsonb_build_object('id', g) FROM generate_series(1,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (946121, 946021, 946022, 'W131D'), (946122, 946022, 946021, 'W131D'),
 (946123, 946021, 946023, 'W131D'), (946124, 946023, 946024, 'W131D'),
 (946125, 946024, 946023, 'W131D'), (946126, 946021, 946025, 'W131D'),
 (946127, 946025, 946026, 'W131D'), (946128, 946026, 946021, 'W131D'),
 (946129, 946022, 946023, 'W131D');
-- Complete graph on 20 nodes.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 946300+g, 'W131K', ARRAY['W131K'], jsonb_build_object('id', g) FROM generate_series(1,20) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 946400 + a*20 + b, 946300+a, 946300+b, 'W131K'
FROM generate_series(1,20) a, generate_series(1,20) b WHERE a < b;
SELECT public.test_store_build() AS cp117_built;
SET plexaridb.count_store_paths = off;
-- The estimator, per graph and direction.
SELECT 'tri both' AS fx, pdb_varexpand_trail_floor(946001, 1, 4, 'both', ARRAY['W131T']) AS floor
UNION ALL SELECT 'tri out', pdb_varexpand_trail_floor(946001, 1, 4, 'out', ARRAY['W131T'])
UNION ALL SELECT 'tri in', pdb_varexpand_trail_floor(946001, 1, 4, 'in', ARRAY['W131T'])
UNION ALL SELECT 'multi both', pdb_varexpand_trail_floor(946011, 1, 4, 'both', ARRAY['W131M'])
UNION ALL SELECT 'multi out', pdb_varexpand_trail_floor(946011, 1, 4, 'out', ARRAY['W131M'])
UNION ALL SELECT 'dir out', pdb_varexpand_trail_floor(946021, 1, 4, 'out', ARRAY['W131D'])
UNION ALL SELECT 'dir in', pdb_varexpand_trail_floor(946021, 1, 4, 'in', ARRAY['W131D'])
UNION ALL SELECT 'dir both', pdb_varexpand_trail_floor(946021, 1, 4, 'both', ARRAY['W131D'])
UNION ALL SELECT 'k20 both', pdb_varexpand_trail_floor(946301, 1, 4, 'both', ARRAY['W131K'])
UNION ALL SELECT 'k20 2..4', pdb_varexpand_trail_floor(946301, 2, 4, 'both', ARRAY['W131K'])
UNION ALL SELECT 'k20 1..6', pdb_varexpand_trail_floor(946301, 1, 6, 'both', ARRAY['W131K']);
-- A relationship type named twice is one type: the estimate is the one the
-- type gives named once.
SELECT fx,
       pdb_varexpand_trail_floor(src, 1, 4, 'both', ARRAY[t, t, t]) =
       pdb_varexpand_trail_floor(src, 1, 4, 'both', ARRAY[t]) AS repeated_type_same_floor
FROM (VALUES ('tri', 946001, 'W131T'), ('multi', 946011, 'W131M'), ('k20', 946301, 'W131K')) AS v(fx, src, t)
ORDER BY fx;
-- The DFS's own per-depth counts (what the floor bounds).
SELECT * FROM pdb_cypher('MATCH (a:W131Tri {id: 1})-[r:W131T*1..1]-(f) RETURN count(*) AS d1');
SELECT * FROM pdb_cypher('MATCH (a:W131Tri {id: 1})-[r:W131T*2..2]-(f) RETURN count(*) AS d2');
SELECT * FROM pdb_cypher('MATCH (a:W131Tri {id: 1})-[r:W131T*3..3]-(f) RETURN count(*) AS d3');
SELECT * FROM pdb_cypher('MATCH (a:W131Tri {id: 1})-[r:W131T*4..4]-(f) RETURN count(*) AS d4');
SELECT * FROM pdb_cypher('MATCH (a:W131Tri {id: 1})-[r:W131T*1..4]->(f) RETURN count(*) AS out_1_4');
SELECT * FROM pdb_cypher('MATCH (a:W131Tri {id: 1})<-[r:W131T*1..4]-(f) RETURN count(*) AS in_1_4');
SELECT * FROM pdb_cypher('MATCH (a:W131Multi {id: 1})-[r:W131M*1..1]-(f) RETURN count(*) AS d1');
SELECT * FROM pdb_cypher('MATCH (a:W131Multi {id: 1})-[r:W131M*2..2]-(f) RETURN count(*) AS d2');
SELECT * FROM pdb_cypher('MATCH (a:W131Multi {id: 1})-[r:W131M*3..3]-(f) RETURN count(*) AS d3');
SELECT * FROM pdb_cypher('MATCH (a:W131Multi {id: 1})-[r:W131M*4..4]-(f) RETURN count(*) AS d4');
SELECT * FROM pdb_cypher('MATCH (a:W131Multi {id: 1})-[r:W131M*1..4]->(f) RETURN count(*) AS out_1_4');
SELECT * FROM pdb_cypher('MATCH (a:W131Dir {id: 1})-[r:W131D*1..1]->(f) RETURN count(*) AS d1');
SELECT * FROM pdb_cypher('MATCH (a:W131Dir {id: 1})-[r:W131D*2..2]->(f) RETURN count(*) AS d2');
SELECT * FROM pdb_cypher('MATCH (a:W131Dir {id: 1})-[r:W131D*3..3]->(f) RETURN count(*) AS d3');
SELECT * FROM pdb_cypher('MATCH (a:W131Dir {id: 1})-[r:W131D*4..4]->(f) RETURN count(*) AS d4');
SELECT * FROM pdb_cypher('MATCH (a:W131Dir {id: 1})<-[r:W131D*1..4]-(f) RETURN count(*) AS in_1_4');
SELECT * FROM pdb_cypher('MATCH (a:W131Dir {id: 1})-[r:W131D*1..4]-(f) RETURN count(*) AS both_1_4');
-- The check before the search: under 8 MB the complete graph's
-- enumeration refuses before the DFS, with the floor in the message;
-- under the default budget it emits exactly that many paths.
SET plexaridb.max_memory_mb = 8;
SELECT * FROM pdb_cypher('MATCH (a:W131K {id: 1})-[r:W131K*1..4]-(f) RETURN count(r) AS n');
RESET plexaridb.max_memory_mb;
SELECT * FROM pdb_cypher('MATCH (a:W131K {id: 1})-[r:W131K*1..4]-(f) RETURN count(r) AS n');
SELECT * FROM pdb_cypher('MATCH (a:W131K {id: 1})-[r:W131K*2..4]-(f) RETURN count(*) AS n_2_4');
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W131T', 'W131M', 'W131D', 'W131K');
DELETE FROM pdb_nodes WHERE node_type IN ('W131Tri', 'W131Multi', 'W131Dir', 'W131K');
SELECT public.test_store_build() IS NOT NULL AS cp117_cleanup_rebuild;

-- ============================================================================
-- A path row costs its payload, not the garbage of building it.  Every
-- variable-length emission site builds each row's path in a per-row
-- memory context and keeps only the finished datums; building it
-- through parse state in the query context would leave four JSONB
-- copies per row behind, many times the path's own size.  The data is
-- a complete graph on 12 nodes, as in the memory-budget section above
-- (12,111 trails at *1..4, which Neo4j also counts): with the
-- relationship variable or a named path referenced, those queries
-- answer under a 64 MB budget, and *1..3 (1,221 trails) under 16 MB.
-- The rendered paths and relationship lists must match the expected
-- output byte for byte, including the chained-prefix form whose list
-- is read off the whole path.  count_store_paths is off so the general
-- executor answers.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W132K';
DELETE FROM pdb_nodes WHERE node_type = 'W132P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 945000+g, 'W132P', ARRAY['W132P'], jsonb_build_object('id', g, 'name', 'node-' || g) FROM generate_series(1,12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 945100 + a*12 + b, 945000+a, 945000+b, 'W132K', jsonb_build_object('w', a + b)
FROM generate_series(1,12) a, generate_series(1,12) b WHERE a < b;
SELECT public.test_store_build() AS cp118_built;
SET plexaridb.count_store_paths = off;
SET plexaridb.max_memory_mb = 64;
SELECT * FROM pdb_cypher('MATCH (a:W132P {id: 1})-[r:W132K*1..4]-(f) RETURN count(r) AS n');
SELECT * FROM pdb_cypher('MATCH q = (a:W132P {id: 1})-[:W132K*1..4]-(f) RETURN count(q) AS n');
SET plexaridb.max_memory_mb = 16;
SELECT * FROM pdb_cypher('MATCH (a:W132P {id: 1})-[r:W132K*1..3]-(f) RETURN count(r) AS n');
RESET plexaridb.max_memory_mb;
-- These hold the exact bytes of the relationship list built from the
-- held edge datums, of the named path with its list, and of the
-- chained-prefix form.
SELECT * FROM pdb_cypher('MATCH (a:W132P {id: 1})-[r:W132K*1..1]-(f:W132P {id: 3}) RETURN r');
SELECT * FROM pdb_cypher('MATCH q = (a:W132P {id: 1})-[r:W132K*2..2]-(f:W132P {id: 3}) WITH q, r, nodes(q)[1] AS mid WHERE mid.id = 2 RETURN q, r');
SELECT * FROM pdb_cypher('MATCH q = (x:W132P {id: 2})-[:W132K]-(a:W132P {id: 1})-[r:W132K*1..1]-(f:W132P {id: 3}) RETURN q, r');
SELECT * FROM pdb_cypher('MATCH q = (x:W132P {id: 2})-[:W132K]-(a:W132P {id: 1})-[r:W132K*1..1]-(f:W132P {id: 3}) RETURN length(q) AS l, size(r) AS s');
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W132K';
DELETE FROM pdb_nodes WHERE node_type = 'W132P';
SELECT public.test_store_build() IS NOT NULL AS cp118_cleanup_rebuild;

-- ============================================================================
-- Trail emission resolves each edge once and assembles the path and
-- relationship-list JSONB directly from the element containers' bytes.
-- The general builders walk every token of every element twice per
-- row; the direct assembler copies container bytes, and the contract is
-- that the bytes are the same.  The properties here nest arrays and
-- objects (and carry a numeric, whose serialisation is padded) so the
-- alignment rules are exercised; every rendering below must match the
-- expected text and column size byte for byte, including the
-- chained-prefix form (built by the general path concatenation, so it
-- shows the two agree) and a path that revisits the source.
-- count_store_paths is off so the general executor answers.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W133K';
DELETE FROM pdb_nodes WHERE node_type = 'W133P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (944001, 'W133P', ARRAY['W133P'], '{"id": 1, "name": "a", "tags": ["x", "y"], "geo": {"lat": 1.5, "lon": -2.25}}'),
 (944002, 'W133P', ARRAY['W133P'], '{"id": 2, "name": "bb", "n": 12345678901234, "nested": {"k": [1, {"deep": true}], "e": {}}}'),
 (944003, 'W133P', ARRAY['W133P'], '{"id": 3, "name": "ccc", "flag": false, "none": null, "s": "a longer string value here"}'),
 (944004, 'W133P', ARRAY['W133P'], '{"id": 4}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (944101, 944001, 944002, 'W133K', '{"w": 1, "since": "2020-01-01", "meta": {"list": [1, 2, 3]}}'),
 (944102, 944002, 944003, 'W133K', '{"w": 2.5}'),
 (944103, 944003, 944001, 'W133K', '{"w": 3, "tags": []}'),
 (944104, 944003, 944004, 'W133K', '{}');
SELECT public.test_store_build() AS cp119_built;
SET plexaridb.count_store_paths = off;
-- Relationship list from held datums (single hop, three hops through the triangle).
SELECT * FROM pdb_cypher('MATCH (a:W133P {id: 1})-[r:W133K*1..1]-(f:W133P {id: 2}) RETURN r');
SELECT x->'r' AS r, pg_column_size(x->'r') AS bytes FROM pdb_cypher('MATCH (a:W133P {id: 1})-[r:W133K*3..3]-(f:W133P {id: 1}) RETURN r') AS x ORDER BY 1::text;
-- Named path with its list: nested properties, the numeric, the revisit of the source at *4..4.
SELECT x->'q' AS q, pg_column_size(x->'q') AS qbytes, x->'r' AS r, pg_column_size(x->'r') AS rbytes FROM pdb_cypher('MATCH q = (a:W133P {id: 1})-[r:W133K*2..2]-(f:W133P {id: 3}) WITH q, r, nodes(q)[1] AS mid WHERE mid.id = 2 RETURN q, r') AS x;
SELECT x->'q' AS q, pg_column_size(x->'q') AS qbytes FROM pdb_cypher('MATCH q = (a:W133P {id: 1})-[:W133K*3..3]-(f:W133P {id: 4}) RETURN q') AS x ORDER BY 1::text;
-- The chained prefix: the general concatenation over a directly built
-- segment.
SELECT x->'q' AS q, pg_column_size(x->'q') AS qbytes, x->'r' AS r FROM pdb_cypher('MATCH q = (z:W133P {id: 4})-[:W133K]-(c:W133P {id: 3})-[r:W133K*1..2]-(f:W133P {id: 2}) RETURN q, r') AS x ORDER BY 1::text;
-- Functions over the direct-built path see the same structure.
SELECT * FROM pdb_cypher('MATCH q = (a:W133P {id: 1})-[r:W133K*2..2]-(f:W133P {id: 3}) WITH q, r, nodes(q)[1] AS mid WHERE mid.id = 2 RETURN length(q) AS l, size(r) AS s, [n IN nodes(q) | n.name] AS names, [e IN r | e.w] AS ws');
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W133K';
DELETE FROM pdb_nodes WHERE node_type = 'W133P';
SELECT public.test_store_build() IS NOT NULL AS cp119_cleanup_rebuild;

-- ============================================================================
-- An edge quantifier over a variable-length
-- relationship list is decided once per distinct edge in the trail
-- emitter, with Cypher's three-valued semantics, and the Filter above
-- passes its input through when every row was decided.  The data is a
-- directed chain whose edges carry `ok` true, false, missing, true:
-- from node 1 the paths are [T], [T,F], [T,F,U], [T,F,U,T].  Every
-- quantifier is checked with plexaridb.push_edge_quantifier on and off
-- (identical rows, which Neo4j also returns), and the declines (a
-- predicate naming another variable, a quantifier over a different
-- list, the chained-prefix form) must be equal either way.  The counter
-- of decided rows shows that the pushed-down check ran.
-- count_store_paths is off so the general executor answers.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W134K';
DELETE FROM pdb_nodes WHERE node_type = 'W134P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 943000+g, 'W134P', ARRAY['W134P'], jsonb_build_object('id', g) FROM generate_series(1,5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (943101, 943001, 943002, 'W134K', '{"ok": true, "w": 1}'),
 (943102, 943002, 943003, 'W134K', '{"ok": false, "w": 2}'),
 (943103, 943003, 943004, 'W134K', '{"w": 3}'),
 (943104, 943004, 943005, 'W134K', '{"ok": true, "w": 4}');
SELECT public.test_store_build() AS cp120_built;
SET plexaridb.count_store_paths = off;
SET plexaridb.push_edge_quantifier = on;
SELECT pdb_gai_stats_reset() IS NOT NULL AS cp120_reset;
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE any(x IN r WHERE x.ok) RETURN collect(f.id) AS any_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE all(x IN r WHERE x.ok) RETURN collect(f.id) AS all_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE none(x IN r WHERE x.ok) RETURN collect(f.id) AS none_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE single(x IN r WHERE x.ok) RETURN collect(f.id) AS single_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE none(x IN r WHERE x.w > 3) RETURN collect(f.id) AS none_w_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE all(x IN r WHERE x.w < 3) RETURN collect(f.id) AS all_w_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE any(x IN r WHERE x.w = a.id) RETURN collect(f.id) AS decline_other_var');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE any(x IN [1, 2] WHERE x = 1) RETURN collect(f.id) AS decline_other_list');
SELECT * FROM pdb_cypher('MATCH q = (z:W134P {id: 1})-[:W134K]->(b:W134P {id: 2})-[r:W134K*1..2]->(f) WHERE any(x IN r WHERE x.ok) RETURN collect(f.id) AS prefix_ids');
-- 4 + 1 + 0 + 2 + 3 + 2 rows decided by the emitter; the declines and
-- the prefix form decide nothing (the Filter did).
SELECT pdb_edge_quant_decided_rows() AS decided_on;
SET plexaridb.push_edge_quantifier = off;
SELECT pdb_gai_stats_reset() IS NOT NULL AS cp120_reset_off;
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE any(x IN r WHERE x.ok) RETURN collect(f.id) AS any_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE all(x IN r WHERE x.ok) RETURN collect(f.id) AS all_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE none(x IN r WHERE x.ok) RETURN collect(f.id) AS none_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE single(x IN r WHERE x.ok) RETURN collect(f.id) AS single_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE none(x IN r WHERE x.w > 3) RETURN collect(f.id) AS none_w_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE all(x IN r WHERE x.w < 3) RETURN collect(f.id) AS all_w_ids');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE any(x IN r WHERE x.w = a.id) RETURN collect(f.id) AS decline_other_var');
SELECT * FROM pdb_cypher('MATCH (a:W134P {id: 1})-[r:W134K*1..4]->(f) WHERE any(x IN [1, 2] WHERE x = 1) RETURN collect(f.id) AS decline_other_list');
SELECT * FROM pdb_cypher('MATCH q = (z:W134P {id: 1})-[:W134K]->(b:W134P {id: 2})-[r:W134K*1..2]->(f) WHERE any(x IN r WHERE x.ok) RETURN collect(f.id) AS prefix_ids');
SELECT pdb_edge_quant_decided_rows() AS decided_off;
RESET plexaridb.push_edge_quantifier;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W134K';
DELETE FROM pdb_nodes WHERE node_type = 'W134P';
SELECT public.test_store_build() IS NOT NULL AS cp120_cleanup_rebuild;

-- ============================================================================
-- Distinct aggregates key entities by their id tagged with the entity
-- kind, read in place, and count(*) accumulates without a datum per
-- row.  Node ids and relationship ids come from separate sequences and
-- can coincide (node 942001 and relationship 942001 here), so a key of
-- the bare _id would make them ONE entry: count(DISTINCT x) over [n, e]
-- would answer 1 and collect(DISTINCT x) would drop the relationship.
-- Neo4j returns every value below; the grouped form, count(DISTINCT
-- f.id), count(*) and count(1) are checked too.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W135K';
DELETE FROM pdb_nodes WHERE node_type = 'W135P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (942001, 'W135P', ARRAY['W135P'], '{"id": 1, "g": "a"}'),
 (942002, 'W135P', ARRAY['W135P'], '{"id": 2, "g": "a"}'),
 (942003, 'W135P', ARRAY['W135P'], '{"id": 3, "g": "b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (942001, 942001, 942002, 'W135K', '{"w": 1}'),
 (942002, 942001, 942003, 'W135K', '{"w": 2}');
SELECT public.test_store_build() AS cp121_built;
SELECT * FROM pdb_cypher('MATCH (n:W135P {id: 1})-[e:W135K]->(m:W135P {id: 2}) UNWIND [n, e] AS x RETURN count(DISTINCT x) AS n_distinct');
SELECT * FROM pdb_cypher('MATCH (n:W135P {id: 1})-[e:W135K]->(m:W135P {id: 2}) UNWIND [n, e, m, n, e] AS x RETURN count(DISTINCT x) AS n_distinct5, size(collect(DISTINCT x)) AS collected');
SELECT * FROM pdb_cypher('MATCH (n:W135P {id: 1})-[e:W135K]->(m) UNWIND [n, e, m] AS x RETURN m.g AS g, count(DISTINCT x) AS n_distinct ORDER BY g');
SELECT * FROM pdb_cypher('MATCH (n:W135P)-[e:W135K]->(m) RETURN count(DISTINCT m.id) AS ids, count(DISTINCT e) AS edges, count(DISTINCT n) AS srcs, count(*) AS rows, count(1) AS ones');
SELECT * FROM pdb_cypher('MATCH (n:W135P)-[e:W135K]->(m) RETURN m.g AS g, count(*) AS rows, count(DISTINCT n) AS srcs ORDER BY g');
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W135K';
DELETE FROM pdb_nodes WHERE node_type = 'W135P';
SELECT public.test_store_build() IS NOT NULL AS cp121_cleanup_rebuild;

-- ============================================================================
-- Allocator policy.  A backend keeps its freed heap between queries
-- instead of returning it to the kernel and page-faulting it back:
-- M_TRIM_THRESHOLD and M_TOP_PAD are set once at library load from two
-- settings fixed at server start, and every backend inherits them.  The
-- checks are the defaults and the context (a session cannot change
-- them).
-- ============================================================================
SHOW plexaridb.malloc_trim_threshold_mb;
SHOW plexaridb.malloc_top_pad_mb;
SET plexaridb.malloc_trim_threshold_mb = 0;
SELECT context, boot_val, min_val, max_val FROM pg_settings WHERE name = 'plexaridb.malloc_trim_threshold_mb';
SELECT context, boot_val, min_val, max_val FROM pg_settings WHERE name = 'plexaridb.malloc_top_pad_mb';
-- The third setting, the mmap threshold: without it glibc maps large
-- blocks individually, and many of the page faults remain.
SHOW plexaridb.malloc_mmap_threshold_mb;
SELECT context, boot_val, min_val, max_val FROM pg_settings WHERE name = 'plexaridb.malloc_mmap_threshold_mb';

-- ============================================================================
-- The trail emitter can fetch its distinct edges by the graph store's
-- heap TIDs (ctid = ANY) instead of by edge id through the B-tree,
-- under the store's freshness check: heap TIDs present, pdb_edges'
-- relfilenumber as built, and the delta and fold segments empty.  Rows
-- are identical either way; pdb_trail_tid_fetches() shows which way
-- ran.  The data checks relationship lists and a named path with the
-- switch on and off, an edge predicate that filters some edges (no
-- JSONB is built for a filtered edge either way), and a path through an
-- edge deleted then re-inserted with the store rebuilt (the rebuilt
-- store names the new row).  count_store_paths is off so the general
-- executor answers.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W137K';
DELETE FROM pdb_nodes WHERE node_type = 'W137P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 941000+g, 'W137P', ARRAY['W137P'], jsonb_build_object('id', g) FROM generate_series(1,5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (941101, 941001, 941002, 'W137K', '{"w": 1}'),
 (941102, 941002, 941003, 'W137K', '{"w": 2}'),
 (941103, 941003, 941004, 'W137K', '{"w": 3}'),
 (941104, 941001, 941003, 'W137K', '{"w": 4}'),
 (941105, 941004, 941005, 'W137K', '{"w": 5}');
SELECT public.test_store_build() AS cp123_built;
SELECT pdb_graph_store_tids_fresh() AS cp123_tids_fresh;
SET plexaridb.count_store_paths = off;
SET plexaridb.trail_fetch_by_tid = on;
SELECT pdb_gai_stats_reset() IS NOT NULL AS cp123_reset;
SELECT * FROM pdb_cypher('MATCH (a:W137P {id: 1})-[r:W137K*1..3]->(f) RETURN f.id AS id, [e IN r | e.w] AS ws ORDER BY id, ws');
SELECT x->'q' AS q FROM pdb_cypher('MATCH q = (a:W137P {id: 1})-[:W137K*2..2]->(f:W137P {id: 3}) RETURN q') AS x ORDER BY 1::text;
SELECT * FROM pdb_cypher('MATCH (a:W137P {id: 1})-[r:W137K*1..3 {w: 2}]->(f) RETURN f.id AS id, [e IN r | e.w] AS ws ORDER BY id');
SELECT * FROM pdb_cypher('MATCH (a:W137P {id: 1})-[r:W137K*1..4]->(f) WHERE all(x IN r WHERE x.w < 5) RETURN collect(f.id) AS ids');
-- The topology is a pdb_graph_am table with no heap rows, so the store
-- carries no heap TIDs -- pdb_graph_store_tids_fresh() is false and the
-- fetch by TID never runs (0 fetches); every fetch below is by edge id and
-- the rows are identical, which is the contract the TID fetch would
-- speed up.  The data stays so the fetch by edge id keeps showing those
-- rows.
SELECT pdb_trail_tid_fetches() > 0 AS tid_arm_ran, pdb_trail_tid_fetches() AS tid_edges;
-- An edge deleted and re-inserted: the rebuilt store must name the new
-- row by its id.
DELETE FROM pdb_edges WHERE edge_id = 941103;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES (941103, 941003, 941004, 'W137K', '{"w": 33}');
SELECT public.test_store_build() AS cp123_rebuilt;
SELECT * FROM pdb_cypher('MATCH (a:W137P {id: 1})-[r:W137K*3..3]->(f) RETURN f.id AS id, [e IN r | e.w] AS ws ORDER BY id, ws');
SET plexaridb.trail_fetch_by_tid = off;
SELECT pdb_gai_stats_reset() IS NOT NULL AS cp123_reset_off;
SELECT * FROM pdb_cypher('MATCH (a:W137P {id: 1})-[r:W137K*1..3]->(f) RETURN f.id AS id, [e IN r | e.w] AS ws ORDER BY id, ws');
SELECT x->'q' AS q FROM pdb_cypher('MATCH q = (a:W137P {id: 1})-[:W137K*2..2]->(f:W137P {id: 3}) RETURN q') AS x ORDER BY 1::text;
SELECT * FROM pdb_cypher('MATCH (a:W137P {id: 1})-[r:W137K*1..3 {w: 2}]->(f) RETURN f.id AS id, [e IN r | e.w] AS ws ORDER BY id');
SELECT * FROM pdb_cypher('MATCH (a:W137P {id: 1})-[r:W137K*1..4]->(f) WHERE all(x IN r WHERE x.w < 5) RETURN collect(f.id) AS ids');
SELECT * FROM pdb_cypher('MATCH (a:W137P {id: 1})-[r:W137K*3..3]->(f) RETURN f.id AS id, [e IN r | e.w] AS ws ORDER BY id, ws');
SELECT pdb_trail_tid_fetches() AS tid_edges_off;
RESET plexaridb.trail_fetch_by_tid;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W137K';
DELETE FROM pdb_nodes WHERE node_type = 'W137P';
SELECT public.test_store_build() IS NOT NULL AS cp123_cleanup_rebuild;

-- ============================================================================
-- An edge's JSONB is written in its binary
-- layout from the system values and the stored property container -- the
-- four system pairs merged into the property pairs in JSONB key order
-- (shorter keys first, then bytewise), reserved keys dropped, scalars and
-- nested containers copied with their entries and re-padded at their new
-- positions -- instead of re-parsing every token through a parse state.
-- The contract is byte identity with the general builder:
-- pdb_edge_jsonb_check(edge_id) builds it both ways from the stored row
-- and compares the bytes; the data covers no properties, keys that sort
-- before, among and after each system key at its length, every scalar
-- type plus nested objects and arrays, an object wide enough that its
-- entries cross the 32-entry offset stride, and reserved keys written
-- into the column directly (Cypher rejects them; both builders drop
-- them).  The renderings and sizes are then checked with the switch on
-- and off.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W138K';
DELETE FROM pdb_nodes WHERE node_type = 'W138P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 940000+g, 'W138P', ARRAY['W138P'], jsonb_build_object('id', g) FROM generate_series(1,3) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (940101, 940001, 940002, 'W138K', '{}'),
 (940102, 940001, 940002, 'W138K', '{"a": "x", "ab": 1, "Abc": 2, "abc": 3, "Wxyz": 4, "abcd": 5, "Ztype": 6, "ztype": 7, "Astart": 8, "zstart": 9, "longerkey": 10}'),
 (940103, 940002, 940003, 'W138K', '{"n": 12345678901234, "f": 2.5, "s": "a longer string value here", "t": true, "b": false, "z": null, "o": {"k": [1, {"deep": true}], "e": {}}, "l": [1, "two", null, [3]], "neg": -0.001, "big": 1e100}'),
 (940105, 940003, 940001, 'W138K', '{"_id": 999, "_type": "bogus", "_start": 1, "_end": 2, "_labels": ["x"], "w": 5}'),
 (940106, 940003, 940001, 'W138K', NULL);
-- 30 property keys make 34 pairs and 68 entries, with offset entries at
-- 0, 32 and 64.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 940104, 940002, 940003, 'W138K',
       (SELECT jsonb_object_agg('k' || lpad(g::text, 2, '0'),
                                CASE WHEN g % 3 = 0 THEN to_jsonb(g * 1.5)
                                     WHEN g % 3 = 1 THEN to_jsonb('v' || g)
                                     ELSE jsonb_build_array(g, jsonb_build_object('i', g)) END)
        FROM generate_series(1, 30) g);
SELECT public.test_store_build() AS cp124_built;
SELECT edge_id, pdb_edge_jsonb_check(edge_id) AS bytes_identical FROM pdb_edges WHERE edge_type = 'W138K' ORDER BY 1;
SELECT pdb_edge_jsonb_check(940999) IS NULL AS missing_edge_is_null;
SET plexaridb.edge_jsonb_direct = on;
SELECT x->'r' AS r, pg_column_size(x->'r') AS bytes FROM pdb_cypher('MATCH ()-[r:W138K]->() RETURN r') AS x ORDER BY (x->'r'->>'_id')::bigint;
SELECT * FROM pdb_cypher('MATCH (a:W138P {id: 1})-[r:W138K]->(b) WHERE r.abc = 3 RETURN r.a AS a, r.Abc AS big_a, r.abc AS small_a, r.zstart AS zs, r.longerkey AS lk, r._type AS t, id(r) AS eid, r._id AS rid');
SELECT * FROM pdb_cypher('MATCH ()-[r:W138K]->() WHERE r.w = 5 RETURN r._type AS t, r._start = id(startNode(r)) AS start_ok, r._end = id(endNode(r)) AS end_ok, r._labels AS no_labels, keys(r) AS ks');
SELECT * FROM pdb_cypher('MATCH ()-[r:W138K]->() WHERE r.n IS NOT NULL RETURN r.n AS n, r.o.k[1].deep AS deep, r.l[3] AS l3, r.z IS NULL AS znull, r.t AND NOT r.b AS tb, r.big AS big');
SELECT * FROM pdb_cypher('MATCH ()-[r:W138K]->() WHERE r.k30 IS NOT NULL RETURN size(keys(r)) AS nkeys, r.k01 AS k01, r.k02[1].i AS k02i, r.k03 AS k03, r.k30 AS k30');
SELECT * FROM pdb_cypher('MATCH (a:W138P {id: 1})-[r:W138K*1..3]->(f) RETURN f.id AS id, [e IN r | id(e)] AS ids ORDER BY id, ids');
SET plexaridb.edge_jsonb_direct = off;
SELECT x->'r' AS r, pg_column_size(x->'r') AS bytes FROM pdb_cypher('MATCH ()-[r:W138K]->() RETURN r') AS x ORDER BY (x->'r'->>'_id')::bigint;
SELECT * FROM pdb_cypher('MATCH (a:W138P {id: 1})-[r:W138K]->(b) WHERE r.abc = 3 RETURN r.a AS a, r.Abc AS big_a, r.abc AS small_a, r.zstart AS zs, r.longerkey AS lk, r._type AS t, id(r) AS eid, r._id AS rid');
SELECT * FROM pdb_cypher('MATCH ()-[r:W138K]->() WHERE r.w = 5 RETURN r._type AS t, r._start = id(startNode(r)) AS start_ok, r._end = id(endNode(r)) AS end_ok, r._labels AS no_labels, keys(r) AS ks');
SELECT * FROM pdb_cypher('MATCH ()-[r:W138K]->() WHERE r.n IS NOT NULL RETURN r.n AS n, r.o.k[1].deep AS deep, r.l[3] AS l3, r.z IS NULL AS znull, r.t AND NOT r.b AS tb, r.big AS big');
SELECT * FROM pdb_cypher('MATCH ()-[r:W138K]->() WHERE r.k30 IS NOT NULL RETURN size(keys(r)) AS nkeys, r.k01 AS k01, r.k02[1].i AS k02i, r.k03 AS k03, r.k30 AS k30');
SELECT * FROM pdb_cypher('MATCH (a:W138P {id: 1})-[r:W138K*1..3]->(f) RETURN f.id AS id, [e IN r | id(e)] AS ids ORDER BY id, ids');
RESET plexaridb.edge_jsonb_direct;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W138K';
DELETE FROM pdb_nodes WHERE node_type = 'W138P';
SELECT public.test_store_build() IS NOT NULL AS cp124_cleanup_rebuild;

-- ============================================================================
-- A pushed-down edge quantifier that is the relationship variable's
-- only reader is decided from the store's hot edge-property pairs by one
-- sorted merge, and the edges are never fetched or built; destinations
-- come from the walk's recorded positions.  The planner proves it is the
-- only reader (no path variable, no other reference above the
-- expansion); the emitter compiles the predicate per edge type through
-- the classifier of the hot-edge section above, and declines to
-- fetching and evaluating the edges when any type does not compile.
-- Rows are identical either way; pdb_native_verdict_edges() shows which
-- way ran.
--   W139K (hot 'w'): a(1)-2{w:5}, 2-3{w:5}, 1-4{w:1}, 4-5{w:5}, 1-6{}
--   (missing), 1-7{w:"s"} (a string, held as the missing-value marker),
--   7-7{w:5} (a self-loop); W139U (not registered): 3-8{w:5}.  The
--   reference is the switch off, the evaluator that an earlier section
--   checks against Neo4j, and each shape's rows must be identical on
--   both.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W139K', 'W139U');
DELETE FROM pdb_nodes WHERE node_type = 'W139P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W139K';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 939000+g, 'W139P', ARRAY['W139P'], jsonb_build_object('id', g, 'odd', g % 2 = 1) FROM generate_series(1,8) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (939101, 939001, 939002, 'W139K', '{"w": 5}'),
 (939102, 939002, 939003, 'W139K', '{"w": 5}'),
 (939103, 939001, 939004, 'W139K', '{"w": 1}'),
 (939104, 939004, 939005, 'W139K', '{"w": 5}'),
 (939105, 939001, 939006, 'W139K', '{}'),
 (939106, 939001, 939007, 'W139K', '{"w": "s"}'),
 (939107, 939007, 939007, 'W139K', '{"w": 5}'),
 (939108, 939003, 939008, 'W139U', '{"w": 5}');
SELECT pdb_store_register_hot_edge_property('w', 'W139K');
SELECT public.test_store_build() AS cp125_built;
SET plexaridb.count_store_paths = off;
CREATE TEMP TABLE cp125_shapes (nm text, q text);
INSERT INTO cp125_shapes VALUES
 ('any',    $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('all',    $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE all(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('none',   $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE none(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('single', $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE single(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('and',    $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE all(x IN r WHERE x.w > 3 AND x.w < 9) RETURN collect(f.id) AS ids$Q$),
 ('undir',  $Q$MATCH (a:W139P {id: 3})-[r:W139K*1..2]-(f) WHERE any(x IN r WHERE x.w = 5) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('dstlbl', $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f:W139P) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('dstwh',  $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) AND f.odd RETURN collect(DISTINCT f.id) AS ids$Q$),
 ('dstmap', $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f {odd: false}) WHERE any(x IN r WHERE x.w > 3) RETURN collect(DISTINCT f.id) AS ids$Q$),
 ('loop',   $Q$MATCH (a:W139P {id: 7})-[r:W139K*1..2]->(f) WHERE all(x IN r WHERE x.w = 5) RETURN f.id AS id, size(collect(f)) AS n$Q$),
 ('multi',  $Q$MATCH (a:W139P {id: 1})-[r:W139K|W139U*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('untyped', $Q$MATCH (a:W139P {id: 1})-[r*1..3]->(f:W139P) WHERE any(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('sizer',  $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN f.id AS id, size(r) AS len ORDER BY id, len$Q$),
 ('retr',   $Q$MATCH (a:W139P {id: 1})-[r:W139K*2..2]->(f) WHERE all(x IN r WHERE x.w > 3) RETURN [e IN r | e.w] AS ws$Q$),
 ('path',   $Q$MATCH p = (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN length(p) AS l, count(*) AS n ORDER BY l$Q$),
 ('float',  $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3.5) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('or',     $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3 OR x.w < 0) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('above',  $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..2]->(f) MATCH (f)-[:W139K]->(g) WHERE any(x IN r WHERE x.w > 3) RETURN g.id AS id, count(*) AS n ORDER BY id$Q$),
 ('two',    $Q$MATCH (a:W139P {id: 1})-[r:W139K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) AND f.id <> 3 AND all(y IN r WHERE y.w IS NOT NULL) RETURN f.id AS id ORDER BY id$Q$);
CREATE TEMP TABLE cp125 (nm text, mode text, r jsonb, native bigint);
DO $$
DECLARE s record; m text; row jsonb; acc jsonb; cnt bigint;
BEGIN
  FOR m IN SELECT unnest(ARRAY['on','off']) LOOP
    EXECUTE 'SET plexaridb.native_edge_verdicts = ' || m;
    FOR s IN SELECT nm, q FROM cp125_shapes ORDER BY nm LOOP
      PERFORM pdb_gai_stats_reset();
      acc := '[]'::jsonb;
      FOR row IN SELECT * FROM pdb_cypher(s.q) LOOP
        acc := acc || jsonb_build_array(row);
      END LOOP;
      SELECT pdb_native_verdict_edges() INTO cnt;
      INSERT INTO cp125 VALUES (s.nm, m, acc, cnt);
    END LOOP;
  END LOOP;
END $$;
RESET plexaridb.native_edge_verdicts;
-- Rows: identical on and off for every shape.
SELECT a.nm, a.r = b.r AS same, a.r AS rows_on
FROM cp125 a JOIN cp125 b ON a.nm = b.nm AND a.mode = 'on' AND b.mode = 'off'
ORDER BY a.nm;
-- Which way ran: the pdb_native_verdict_edges() counter is > 0 with the
-- switch on for the shapes where the quantifier is r's only reader over
-- the hot type (any/all/none/single/and/undir/dstlbl/dstwh/dstmap/loop),
-- 0 for the shapes that defeat the proof (sizer/retr/path; 'two', where
-- a second quantifier over r stays in the Filter; 'above', where the
-- Filter carrying the quantifier is not the expansion's parent), for the
-- multi-type walk with an unregistered type and the untyped walk (they
-- decline: a type does not compile), for the float literal and the OR
-- (the compiler declines), and 0 for everything with the switch off.
SELECT nm, mode, native > 0 AS native_arm FROM cp125 ORDER BY mode DESC, nm;
DROP TABLE cp125; DROP TABLE cp125_shapes;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped; hot registration too)
DELETE FROM pdb_edges WHERE edge_type IN ('W139K', 'W139U');
DELETE FROM pdb_nodes WHERE node_type = 'W139P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W139K';
SELECT public.test_store_build() IS NOT NULL AS cp125_cleanup_rebuild;

-- ============================================================================
-- The trail emitter assigns edge ordinals by one radix sort of the
-- flattened path-edge ids (ordinal = rank of the distinct id) and maps
-- fetched rows back by merge (id order for the fetch by edge id, TID
-- order for the fetch by TID, where the row's ctid is selected, and a
-- binary search for any row out of order), with no hash.  The checks
-- below run the same shapes every way (TID fetch on/off, verdicts from
-- the hot pairs on/off) and must agree row for row: undirected paths that
-- share edges in both traversal directions with relationship lists and
-- a named path, an edge predicate that drops some fetched rows (the
-- merge skips), and edge ids above 2^16 and 2^32 (the sort's pass
-- count follows the largest id).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W140K';
DELETE FROM pdb_nodes WHERE node_type = 'W140P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W140K';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 938000+g, 'W140P', ARRAY['W140P'], jsonb_build_object('id', g) FROM generate_series(1,5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (938101,            938001, 938002, 'W140K', '{"w": 1}'),
 (70001,             938002, 938003, 'W140K', '{"w": 2}'),
 (4294967301,        938003, 938001, 'W140K', '{"w": 3}'),
 (938104,            938003, 938004, 'W140K', '{"w": 4}'),
 (8589934597,        938004, 938005, 'W140K', '{"w": 5}'),
 (938106,            938001, 938003, 'W140K', '{"w": 6}');
SELECT pdb_store_register_hot_edge_property('w', 'W140K');
SELECT public.test_store_build() AS cp126_built;
SET plexaridb.count_store_paths = off;
CREATE TEMP TABLE cp126_shapes (nm text, q text);
INSERT INTO cp126_shapes VALUES
 ('lists',  $Q$MATCH (a:W140P {id: 1})-[r:W140K*1..3]-(f) RETURN f.id AS id, [e IN r | id(e)] AS ids ORDER BY id, ids$Q$),
 ('path',   $Q$MATCH q = (a:W140P {id: 1})-[:W140K*2..3]-(f:W140P {id: 3}) RETURN [n IN nodes(q) | n.id] AS ns, [e IN relationships(q) | e.w] AS ws ORDER BY ns, ws$Q$),
 ('pred',   $Q$MATCH (a:W140P {id: 1})-[r:W140K*1..3 {w: 3}]-(f) RETURN f.id AS id, [e IN r | e.w] AS ws ORDER BY id, ws$Q$),
 ('where',  $Q$MATCH (a:W140P {id: 1})-[r:W140K*1..3]-(f) WHERE all(x IN r WHERE x.w <> 4) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('quant',  $Q$MATCH (a:W140P {id: 1})-[r:W140K*1..3]-(f) WHERE any(x IN r WHERE x.w > 4) RETURN f.id AS id, count(*) AS n ORDER BY id$Q$),
 ('big',    $Q$MATCH (a:W140P {id: 4})-[r:W140K*1..2]-(f) RETURN f.id AS id, [e IN r | id(e)] AS ids ORDER BY id, ids$Q$);
CREATE TEMP TABLE cp126 (nm text, mode text, r jsonb);
DO $$
DECLARE s record; m text; row jsonb; acc jsonb;
BEGIN
  FOR m IN SELECT unnest(ARRAY['tid+native','id+native','tid+eval','id+eval']) LOOP
    EXECUTE 'SET plexaridb.trail_fetch_by_tid = ' || CASE WHEN m LIKE 'tid%' THEN 'on' ELSE 'off' END;
    EXECUTE 'SET plexaridb.native_edge_verdicts = ' || CASE WHEN m LIKE '%native' THEN 'on' ELSE 'off' END;
    FOR s IN SELECT nm, q FROM cp126_shapes ORDER BY nm LOOP
      acc := '[]'::jsonb;
      FOR row IN SELECT * FROM pdb_cypher(s.q) LOOP
        acc := acc || jsonb_build_array(row);
      END LOOP;
      INSERT INTO cp126 VALUES (s.nm, m, acc);
    END LOOP;
  END LOOP;
END $$;
RESET plexaridb.trail_fetch_by_tid;
RESET plexaridb.native_edge_verdicts;
SELECT nm, count(DISTINCT r) AS distinct_answers, min(r::text) AS rows_all_arms FROM cp126 GROUP BY nm ORDER BY nm;
DROP TABLE cp126; DROP TABLE cp126_shapes;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped; hot registration too)
DELETE FROM pdb_edges WHERE edge_type = 'W140K';
DELETE FROM pdb_nodes WHERE node_type = 'W140P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W140K';
SELECT public.test_store_build() IS NOT NULL AS cp126_cleanup_rebuild;

-- ============================================================================
-- An ungrouped count(DISTINCT dst) directly
-- over a var-length expansion (or over the Filter carrying its decided
-- quantifier) is counted in the trail emitter: destination ordinals are
-- marked instead of rows built, their node ids feed a set shared across
-- the expansion's sources, and the node rows are not fetched unless a
-- destination filter reads them.  Rows any other path still emits are
-- folded into the same set.  The answer is identical either way;
-- pdb_count_dst_in_emitter() shows which way ran.  count_store_paths
-- is off so the level-by-level tiers do not answer these shapes first.
--   W141K (hot 'w'): 1-2{5}, 2-3{5}, 1-4{1}, 4-5{5}, 1-6{}, 3-1{5}, 3-7{5};
--   W141U (unregistered): 1-9{5}, 9-3{5}; node 8 isolated.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W141K', 'W141U');
DELETE FROM pdb_nodes WHERE node_type = 'W141P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W141K';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 937000+g, 'W141P', ARRAY['W141P'], jsonb_build_object('id', g, 'odd', g % 2 = 1) FROM generate_series(1,9) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (937101, 937001, 937002, 'W141K', '{"w": 5}'),
 (937102, 937002, 937003, 'W141K', '{"w": 5}'),
 (937103, 937001, 937004, 'W141K', '{"w": 1}'),
 (937104, 937004, 937005, 'W141K', '{"w": 5}'),
 (937105, 937001, 937006, 'W141K', '{}'),
 (937106, 937003, 937001, 'W141K', '{"w": 5}'),
 (937107, 937003, 937007, 'W141K', '{"w": 5}'),
 (937108, 937001, 937009, 'W141U', '{"w": 5}'),
 (937109, 937009, 937003, 'W141U', '{"w": 5}');
SELECT pdb_store_register_hot_edge_property('w', 'W141K');
SELECT public.test_store_build() AS cp127_built;
SET plexaridb.count_store_paths = off;
CREATE TEMP TABLE cp127_shapes (nm text, q text);
INSERT INTO cp127_shapes VALUES
 ('any',     $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('all',     $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('none',    $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f) WHERE none(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('single',  $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f) WHERE single(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('unreg',   $Q$MATCH (a:W141P {id: 1})-[r:W141U*1..2]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('bare',    $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f) RETURN count(DISTINCT f) AS n$Q$),
 ('dstlbl',  $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f:W141P) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('dstmap',  $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f {odd: true}) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('epred',   $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3 {w: 5}]->(f) RETURN count(DISTINCT f) AS n$Q$),
 ('undir',   $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]-(f) RETURN count(DISTINCT f) AS n$Q$),
 ('multi',   $Q$UNWIND [1, 2, 3, 8] AS s MATCH (a:W141P {id: s})-[r:W141K*1..2]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n$Q$),
 ('nopath',  $Q$MATCH (a:W141P {id: 8})-[r:W141K*1..3]->(f) RETURN count(DISTINCT f) AS n$Q$),
 ('twoagg',  $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n, count(*) AS rows$Q$),
 ('grouped', $Q$UNWIND [1, 2] AS s MATCH (a:W141P {id: s})-[r:W141K*1..2]->(f) RETURN a.id AS id, count(DISTINCT f) AS n ORDER BY id$Q$),
 ('conj',    $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) AND f.id <> 3 RETURN count(DISTINCT f) AS n$Q$),
 ('conj2',   $Q$MATCH (a:W141P {id: 1})-[r:W141K*1..3]->(f) WHERE any(x IN r WHERE x.w > 3) AND size(r) < 3 RETURN count(DISTINCT f) AS n$Q$);
CREATE TEMP TABLE cp127 (nm text, mode text, r jsonb, native bigint);
DO $$
DECLARE s record; m text; row jsonb; acc jsonb; cnt bigint;
BEGIN
  FOR m IN SELECT unnest(ARRAY['on','off']) LOOP
    EXECUTE 'SET plexaridb.count_distinct_dst_in_emitter = ' || m;
    FOR s IN SELECT nm, q FROM cp127_shapes ORDER BY nm LOOP
      PERFORM pdb_gai_stats_reset();
      acc := '[]'::jsonb;
      FOR row IN SELECT * FROM pdb_cypher(s.q) LOOP
        acc := acc || jsonb_build_array(row);
      END LOOP;
      SELECT pdb_count_dst_in_emitter() INTO cnt;
      INSERT INTO cp127 VALUES (s.nm, m, acc, cnt);
    END LOOP;
  END LOOP;
END $$;
RESET plexaridb.count_distinct_dst_in_emitter;
SELECT a.nm, a.r = b.r AS same, a.r AS rows_on
FROM cp127 a JOIN cp127 b ON a.nm = b.nm AND a.mode = 'on' AND b.mode = 'off'
ORDER BY a.nm;
-- The emitter counted (> 0) with the switch on for the shapes the trail
-- emitter answers: the four quantifiers, the unregistered type (which
-- fetches the edges), dstlbl, dstmap, multi (the shared set across
-- sources), and conj (the planner moved the pushable destination
-- conjunct into the expansion, so the Filter carries only the
-- quantifier).  0 for nopath (nothing to count), for bare/epred/undir
-- (no relationship reference: the general emission builds rows and the
-- count folds them, with the same answer), for twoagg, grouped and
-- conj2 (they decline: a conjunct over r stays in the Filter), and for
-- everything with the switch off.
SELECT nm, mode, native > 0 AS emitter_counted FROM cp127 ORDER BY mode DESC, nm;
DROP TABLE cp127; DROP TABLE cp127_shapes;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped; hot registration too)
DELETE FROM pdb_edges WHERE edge_type IN ('W141K', 'W141U');
DELETE FROM pdb_nodes WHERE node_type = 'W141P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W141K';
SELECT public.test_store_build() IS NOT NULL AS cp127_cleanup_rebuild;

-- ============================================================================
-- The trail emitter resolves destination and endpoint identities
-- without a hash: in count mode with enough paths per store node, a
-- bitmap over the store's CSR indices marks each passing path's
-- destination (the neighbour index of its last adjacency entry) and the
-- set bits are walked into the shared set; otherwise the verdicts from
-- the hot pairs rank their passing destinations by radix sort, the
-- edge fetch ranks every fetched edge's two endpoints, and the node
-- fetch maps its rows back by merge over the ranked ids.  There is no
-- switch (every way uses one function): the expected output holds the
-- answers, checked every way.  This test's store holds a few dozen
-- nodes, so every count-mode shape here takes the dense (bitmap) way,
-- as pdb_dst_bitmap_paths() shows, and the row-mode shapes exercise
-- the sort-ranked ordinals both ways.
--   W142K (hot 'w'): a hub 1 -> 2..6 {w:5}, 2..6 -> 7 {w:5}, 7 -> 1
--   {w:1}, 3 -> 4 {w:5}; W142U (unregistered): 1 -> 8, 8 -> 7.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W142K', 'W142U');
DELETE FROM pdb_nodes WHERE node_type = 'W142P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W142K';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 936000+g, 'W142P', ARRAY['W142P'], jsonb_build_object('id', g, 'odd', g % 2 = 1) FROM generate_series(1,8) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 936100+g, 936001, 936000+g, 'W142K', '{"w": 5}' FROM generate_series(2,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 936110+g, 936000+g, 936007, 'W142K', '{"w": 5}' FROM generate_series(2,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (936121, 936007, 936001, 'W142K', '{"w": 1}'),
 (936122, 936003, 936004, 'W142K', '{"w": 5}'),
 (936131, 936001, 936008, 'W142U', '{"w": 5}'),
 (936132, 936008, 936007, 'W142U', '{"w": 5}');
SELECT pdb_store_register_hot_edge_property('w', 'W142K');
SELECT public.test_store_build() AS cp128_built;
SET plexaridb.count_store_paths = off;
-- dense regime, count mode: every W142P node is reached from the hub
SELECT pdb_gai_stats_reset() IS NOT NULL AS cp128_reset;
SELECT * FROM pdb_cypher('MATCH (a:W142P {id: 1})-[r:W142K*1..4]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n');
SELECT pdb_count_dst_in_emitter() AS cp128_dense_counted, pdb_dst_bitmap_paths() AS cp128_bitmap_paths;
-- one hop from a leaf, still count mode
SELECT * FROM pdb_cypher('MATCH (a:W142P {id: 3})-[r:W142K*1..1]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n');
-- several sources sharing destinations, count mode and row mode
SELECT * FROM pdb_cypher('UNWIND [2, 3, 4, 5, 6] AS s MATCH (a:W142P {id: s})-[r:W142K*1..2]->(f) WHERE all(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n');
SELECT * FROM pdb_cypher('UNWIND [2, 3, 4, 5, 6] AS s MATCH (a:W142P {id: s})-[r:W142K*1..2]->(f) WHERE all(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS paths ORDER BY id');
-- undirected walk whose destination set includes the source; row mode
SELECT * FROM pdb_cypher('MATCH (a:W142P {id: 1})-[r:W142K*1..2]-(f) WHERE any(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS paths ORDER BY id');
SELECT * FROM pdb_cypher('MATCH (a:W142P {id: 1})-[r:W142K*1..2]-(f) WHERE any(x IN r WHERE x.w > 3) RETURN count(DISTINCT f) AS n');
-- Fetching the edges: an edge predicate with a named path, and an unregistered type
SELECT x->'q' AS q FROM pdb_cypher('MATCH q = (a:W142P {id: 1})-[r:W142K*2..3 {w: 5}]->(f) RETURN q') AS x ORDER BY 1::text;
SELECT * FROM pdb_cypher('MATCH (a:W142P {id: 1})-[r:W142U*1..2]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN f.id AS id, [e IN r | id(e)] AS ids ORDER BY id');
SELECT * FROM pdb_cypher('MATCH (a:W142P {id: 1})-[r:W142K*1..3]->(f:W142P {odd: true}) WHERE any(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS paths ORDER BY id');
-- row-mode shapes take the sort-ranked ordinals: no bitmap paths since the reset
SELECT pdb_gai_stats_reset() IS NOT NULL AS cp128_reset2;
SELECT * FROM pdb_cypher('MATCH (a:W142P {id: 1})-[r:W142K*1..2]->(f) WHERE any(x IN r WHERE x.w > 3) RETURN f.id AS id, count(*) AS paths ORDER BY id');
SELECT pdb_dst_bitmap_paths() AS cp128_bitmap_paths_row_mode;
SET plexaridb.count_store_paths = on;
-- Cleanup (scoped; hot registration too)
DELETE FROM pdb_edges WHERE edge_type IN ('W142K', 'W142U');
DELETE FROM pdb_nodes WHERE node_type = 'W142P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W142K';
SELECT public.test_store_build() IS NOT NULL AS cp128_cleanup_rebuild;

-- ============================================================================
-- A node's JSONB and each result row's
-- JSONB are written in their binary layout -- the node builder merges _id
-- and the label array (a nested string-array container) into the stored
-- property pairs in key order, reserved keys dropped; the row builder extracts
-- scalar column values and copies container values into one object in key
-- order, declining to the general builder on a duplicate or empty column
-- name -- instead of re-tokenising every object through a parse state.
-- The contract is byte identity with the general builder:
-- pdb_node_jsonb_check(node_id) builds it both ways from the stored row
-- and compares; plexaridb.jsonb_direct_verify builds every node,
-- relationship and row both ways during a query and errors on the first differing
-- byte, pdb_jsonb_direct_verified() counting the comparisons.  Nodes:
-- no properties, several labels with keys that sort before, among and
-- after each system key at its length, every scalar type plus nested
-- containers, reserved keys written into the column, NULL properties, a
-- property object wide enough to cross the 32-entry offset stride, an
-- empty label and one with a space; a non-object property datum is
-- refused when written.  Rows: projections of every value kind,
-- RETURN *, aggregates, a WITH chain, a path, a duplicate column name, an
-- unaliased expression, a row wider than the stack pair list, and the
-- Bolt entry point's column-order array.  The renderings and sizes are
-- checked with the switches on and off.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W144K';
DELETE FROM pdb_nodes WHERE node_type = 'W144P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (935001, 'W144P', ARRAY['W144P'], '{}'),
 (935002, 'W144P', ARRAY['W144P', 'W144Q', 'Zed'], '{"a": "x", "ab": 1, "Abc": 2, "abc": 3, "Aabcdef": 4, "abcdefg": 5, "_labelz": 6, "longerkey8": 7, "w": 5}'),
 (935003, 'W144P', ARRAY['W144P'], '{"n": 12345678901234, "f": 2.5, "s": "a longer string value here", "t": true, "b": false, "z": null, "o": {"k": [1, {"deep": true}], "e": {}}, "l": [1, "two", null, [3]], "neg": -0.001, "big": 1e100, "w": 6}'),
 (935004, 'W144P', ARRAY['W144P'], '{"_id": 999, "_type": "bogus", "_start": 1, "_end": 2, "_labels": ["x"], "w": 7}'),
 (935005, 'W144P', ARRAY['W144P'], NULL),
 (935007, 'W144P', ARRAY['W144P', '', 'Has Space'], '{"w": 9}');
-- A property datum that is not an object is refused when written, so no
-- stored node carries one: the insert fails and the node is absent.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (935008, 'W144P', ARRAY['W144P'], '[1, 2]');
SELECT count(*) AS non_object_stored FROM pdb_nodes WHERE node_id = 935008;
-- 31 numbered keys plus w make 32 property keys; with _id and _labels
-- that is 34 pairs and 68 entries, with offset entries at 0, 32 and 64.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 935006, 'W144P', ARRAY['W144P'],
       (SELECT jsonb_object_agg('k' || lpad(g::text, 2, '0'),
                                CASE WHEN g % 3 = 0 THEN to_jsonb(g * 1.5)
                                     WHEN g % 3 = 1 THEN to_jsonb('v' || g)
                                     ELSE jsonb_build_array(g, jsonb_build_object('i', g)) END)
        FROM generate_series(1, 31) g) || '{"w": 8}';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (935101, 935002, 935003, 'W144K', '{"since": 2020}'),
 (935102, 935003, 935004, 'W144K', '{}');
SELECT public.test_store_build() AS cp129_built;
SELECT node_id, pdb_node_jsonb_check(node_id) AS bytes_identical FROM pdb_nodes WHERE node_type = 'W144P' ORDER BY 1;
SELECT pdb_node_jsonb_check(935999) IS NULL AS missing_node_is_null;
-- Verify mode builds every object of every row shape both ways; the count advances and nothing errors.
CREATE TEMP TABLE w144_before AS SELECT pdb_jsonb_direct_verified() AS n;
SET plexaridb.node_jsonb_direct = on;
SET plexaridb.row_jsonb_direct = on;
SET plexaridb.jsonb_direct_verify = on;
SELECT x->'n' AS n, pg_column_size(x) AS bytes FROM pdb_cypher('MATCH (n:W144P) RETURN n') AS x ORDER BY (x->'n'->>'_id')::bigint;
SELECT x, pg_column_size(x) AS bytes FROM pdb_cypher('MATCH (a:W144P)-[r:W144K]->(b) WHERE r.since = 2020 RETURN a, r, b, [a, r] AS l, {k: a.w, m: [1, null, "s"]} AS mp, a.w AS s, 1.5 AS f, true AS t, null AS z, "str" AS str, a.Abc AS big_a, a.abc AS small_a, a.longerkey8 AS lk') AS x;
SELECT x FROM pdb_cypher('MATCH (a:W144P {w: 5})-[r:W144K]->(b) RETURN *') AS x;
SELECT x FROM pdb_cypher('MATCH p = (a:W144P {w: 5})-[r:W144K*1..2]->(b) RETURN p, length(p) AS len ORDER BY len') AS x;
-- ws is sorted in the outer SQL projection, not in the query: collect()
-- guarantees no order without an explicit one, and the scan order can
-- change between runs of the same code.  The Cypher stays as it is on
-- purpose: this file tests aggregate PUSHDOWN, and an ordering stage
-- inside the query could change which pushdown runs and quietly weaken
-- the check.
SELECT jsonb_set(x, '{ws}',
                 (SELECT COALESCE(jsonb_agg(v ORDER BY v), '[]'::jsonb)
                    FROM jsonb_array_elements(x->'ws') v)) AS x
  FROM pdb_cypher('MATCH (n:W144P) RETURN count(n) AS c, count(n.w) AS cw, sum(n.w) AS sw, collect(n.w) AS ws, min(n.w) AS mn') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) RETURN size(labels(n)) AS nl, count(*) AS c, collect(n.w) AS ws ORDER BY nl') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) WITH n.w AS w, count(*) AS c WHERE w IS NOT NULL RETURN w, c ORDER BY w') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) WHERE n.w IN [5, 6] RETURN n.w, n.w, labels(n) ORDER BY n.w') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P {w: 7}) RETURN n.w + 1, keys(n) AS ks, n._labels AS labs, n._id = id(n) AS id_ok, n._type AS no_type') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) WHERE n.k30 IS NOT NULL RETURN size(keys(n)) AS nkeys, n.k01 AS k01, n.k02[1].i AS k02i, n.k03 AS k03, n.k31 AS k31, n.w AS w') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) WHERE n.n IS NOT NULL RETURN n.n AS n, n.o.k[1].deep AS deep, n.l[3] AS l3, n.z IS NULL AS znull, n.t AND NOT n.b AS tb, n.big AS big, n.neg AS neg') AS x;
SELECT x FROM pdb_cypher('RETURN 1 AS c01, 2 AS c02, 3 AS c03, 4 AS c04, 5 AS c05, 6 AS c06, 7 AS c07, 8 AS c08, 9 AS c09, 10 AS c10, 11 AS c11, 12 AS c12, 13 AS c13, 14 AS c14, 15 AS c15, 16 AS c16, 17 AS c17, 18 AS c18, 19 AS c19, 20 AS c20, 21 AS c21, 22 AS c22, 23 AS c23, 24 AS c24, 25 AS c25, 26 AS c26, 27 AS c27, 28 AS c28, 29 AS c29, 30 AS c30, 31 AS c31, 32 AS c32, [33] AS c33, {v: 34} AS c34, "35" AS c35') AS x;
SELECT x FROM pdb_cypher('UNWIND [1, null, "s", [1], {m: 1}, true] AS v RETURN v, v IS NULL AS isnull') AS x;
SELECT x FROM pdb_cypher_bolt('MATCH (a:W144P {w: 5})-[r:W144K]->(b) RETURN b.w AS bw, a, r.since AS since, labels(b) AS lb') AS x;
SELECT x FROM pdb_cypher_bolt('MATCH (n:W144P) RETURN count(*) AS total, sum(n.w) AS sw') AS x;
SELECT pdb_jsonb_direct_verified() - n > 0 AS cp129_verify_advanced FROM w144_before;
SET plexaridb.jsonb_direct_verify = off;
-- The general builders give the same renderings and sizes.
SET plexaridb.node_jsonb_direct = off;
SET plexaridb.row_jsonb_direct = off;
SELECT x->'n' AS n, pg_column_size(x) AS bytes FROM pdb_cypher('MATCH (n:W144P) RETURN n') AS x ORDER BY (x->'n'->>'_id')::bigint;
SELECT x, pg_column_size(x) AS bytes FROM pdb_cypher('MATCH (a:W144P)-[r:W144K]->(b) WHERE r.since = 2020 RETURN a, r, b, [a, r] AS l, {k: a.w, m: [1, null, "s"]} AS mp, a.w AS s, 1.5 AS f, true AS t, null AS z, "str" AS str, a.Abc AS big_a, a.abc AS small_a, a.longerkey8 AS lk') AS x;
SELECT x FROM pdb_cypher('MATCH (a:W144P {w: 5})-[r:W144K]->(b) RETURN *') AS x;
SELECT x FROM pdb_cypher('MATCH p = (a:W144P {w: 5})-[r:W144K*1..2]->(b) RETURN p, length(p) AS len ORDER BY len') AS x;
-- ws is sorted in the outer SQL projection, not in the query: collect()
-- guarantees no order without an explicit one, and the scan order can
-- change between runs of the same code.  The Cypher stays as it is on
-- purpose: this file tests aggregate PUSHDOWN, and an ordering stage
-- inside the query could change which pushdown runs and quietly weaken
-- the check.
SELECT jsonb_set(x, '{ws}',
                 (SELECT COALESCE(jsonb_agg(v ORDER BY v), '[]'::jsonb)
                    FROM jsonb_array_elements(x->'ws') v)) AS x
  FROM pdb_cypher('MATCH (n:W144P) RETURN count(n) AS c, count(n.w) AS cw, sum(n.w) AS sw, collect(n.w) AS ws, min(n.w) AS mn') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) RETURN size(labels(n)) AS nl, count(*) AS c, collect(n.w) AS ws ORDER BY nl') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) WITH n.w AS w, count(*) AS c WHERE w IS NOT NULL RETURN w, c ORDER BY w') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) WHERE n.w IN [5, 6] RETURN n.w, n.w, labels(n) ORDER BY n.w') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P {w: 7}) RETURN n.w + 1, keys(n) AS ks, n._labels AS labs, n._id = id(n) AS id_ok, n._type AS no_type') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) WHERE n.k30 IS NOT NULL RETURN size(keys(n)) AS nkeys, n.k01 AS k01, n.k02[1].i AS k02i, n.k03 AS k03, n.k31 AS k31, n.w AS w') AS x;
SELECT x FROM pdb_cypher('MATCH (n:W144P) WHERE n.n IS NOT NULL RETURN n.n AS n, n.o.k[1].deep AS deep, n.l[3] AS l3, n.z IS NULL AS znull, n.t AND NOT n.b AS tb, n.big AS big, n.neg AS neg') AS x;
SELECT x FROM pdb_cypher('RETURN 1 AS c01, 2 AS c02, 3 AS c03, 4 AS c04, 5 AS c05, 6 AS c06, 7 AS c07, 8 AS c08, 9 AS c09, 10 AS c10, 11 AS c11, 12 AS c12, 13 AS c13, 14 AS c14, 15 AS c15, 16 AS c16, 17 AS c17, 18 AS c18, 19 AS c19, 20 AS c20, 21 AS c21, 22 AS c22, 23 AS c23, 24 AS c24, 25 AS c25, 26 AS c26, 27 AS c27, 28 AS c28, 29 AS c29, 30 AS c30, 31 AS c31, 32 AS c32, [33] AS c33, {v: 34} AS c34, "35" AS c35') AS x;
SELECT x FROM pdb_cypher('UNWIND [1, null, "s", [1], {m: 1}, true] AS v RETURN v, v IS NULL AS isnull') AS x;
SELECT x FROM pdb_cypher_bolt('MATCH (a:W144P {w: 5})-[r:W144K]->(b) RETURN b.w AS bw, a, r.since AS since, labels(b) AS lb') AS x;
SELECT x FROM pdb_cypher_bolt('MATCH (n:W144P) RETURN count(*) AS total, sum(n.w) AS sw') AS x;
RESET plexaridb.node_jsonb_direct;
RESET plexaridb.row_jsonb_direct;
RESET plexaridb.jsonb_direct_verify;
DROP TABLE w144_before;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W144K';
DELETE FROM pdb_nodes WHERE node_type = 'W144P';
SELECT public.test_store_build() IS NOT NULL AS cp129_cleanup_rebuild;

-- ============================================================================
-- A literal LIMIT is pushed into the scan only on the exact chain
-- (Limit, at most one literal SKIP, Project, ScanNodes), at any size,
-- and never through an Aggregate or a Distinct (nor, on their way to the
-- scan, an Expand or a VarExpand), because the LIMIT above them bounds
-- groups or distinct values, not input rows.  Pushed through either,
-- max(v) LIMIT 1 would answer the first row's v, and DISTINCT b LIMIT 3
-- the distinct values of three rows.
-- Every answer below is checked against the same query without the LIMIT
-- (30 nodes v = 1..30, g = v % 3, b = one of five strings by v % 5; a
-- hub with ten friends covering all five b's; a chain for *1..2).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W145K';
DELETE FROM pdb_nodes WHERE node_type = 'W145P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 934000+g, 'W145P', ARRAY['W145P'],
       jsonb_build_object('v', g, 'g', g % 3, 'b', (ARRAY['ie','ff','cr','sa','op'])[(g % 5) + 1])
FROM generate_series(1,30) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 934100+g, 934001, 934000+g, 'W145K', '{}' FROM generate_series(2,11) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 934200+g, 934011, 934000+g, 'W145K', '{}' FROM generate_series(12,16) g;
SELECT public.test_store_build() AS cp130_built;
-- aggregates under LIMIT 1: the same as without it
SELECT * FROM pdb_cypher('MATCH (n:W145P) RETURN max(n.v) AS mx, min(n.v) AS mn, sum(n.v) AS s, avg(n.v) AS a, count(*) AS c, size(collect(n.v)) AS cl LIMIT 1');
SELECT * FROM pdb_cypher('MATCH (n:W145P) RETURN max(n.v) AS mx, min(n.v) AS mn, sum(n.v) AS s, avg(n.v) AS a, count(*) AS c, size(collect(n.v)) AS cl');
SELECT * FROM pdb_cypher('MATCH (n:W145P) RETURN n.g AS g, max(n.v) AS mx, count(*) AS c ORDER BY g LIMIT 2');
SELECT * FROM pdb_cypher('MATCH (n:W145P) RETURN n.g AS g, max(n.v) AS mx, count(*) AS c ORDER BY g');
SELECT x FROM pdb_cypher('MATCH (n:W145P) RETURN n.g AS g, sum(n.v) AS s LIMIT 5') AS x ORDER BY x::text;
SELECT x FROM pdb_cypher('MATCH (n:W145P) RETURN n.g AS g, sum(n.v) AS s') AS x ORDER BY x::text;
SELECT * FROM pdb_cypher('MATCH (n:W145P) WITH n.g AS g, max(n.v) AS m RETURN g, m ORDER BY g LIMIT 2');
SELECT * FROM pdb_cypher('MATCH (n:W145P) WITH n.g AS g, max(n.v) AS m RETURN g, m ORDER BY g');
-- DISTINCT under a LIMIT below the distinct count: exactly LIMIT rows
SELECT count(*) AS distinct_b_limit_3 FROM pdb_cypher('MATCH (n:W145P) RETURN DISTINCT n.b AS b LIMIT 3') AS x;
SELECT count(*) AS distinct_b FROM pdb_cypher('MATCH (n:W145P) RETURN DISTINCT n.b AS b') AS x;
SELECT count(*) AS with_distinct_g_limit_2 FROM pdb_cypher('MATCH (n:W145P) WITH DISTINCT n.g AS g RETURN g LIMIT 2') AS x;
-- an Expand and a VarExpand below the Distinct
SELECT count(*) AS expand_distinct_limit_3 FROM pdb_cypher('MATCH (h:W145P {v: 1})-[:W145K]->(f) RETURN DISTINCT f.b AS b LIMIT 3') AS x;
SELECT count(*) AS expand_distinct FROM pdb_cypher('MATCH (h:W145P {v: 1})-[:W145K]->(f) RETURN DISTINCT f.b AS b') AS x;
SELECT count(*) AS varexpand_distinct_limit_4 FROM pdb_cypher('MATCH (h:W145P {v: 1})-[:W145K*1..2]->(f) RETURN DISTINCT f.b AS b LIMIT 4') AS x;
SELECT count(*) AS varexpand_distinct FROM pdb_cypher('MATCH (h:W145P {v: 1})-[:W145K*1..2]->(f) RETURN DISTINCT f.b AS b') AS x;
SELECT * FROM pdb_cypher('MATCH (h:W145P {v: 1})-[:W145K]->(f) RETURN max(f.v) AS mx, count(*) AS c LIMIT 1');
SELECT * FROM pdb_cypher('MATCH (h:W145P {v: 1})-[:W145K]->(f) RETURN max(f.v) AS mx, count(*) AS c');
-- the exact chain at any size, and a literal SKIP as OFFSET
SELECT count(*) AS scan_limit_20000 FROM pdb_cypher('MATCH (n:W145P) RETURN n.v AS v LIMIT 20000') AS x;
SELECT count(*) AS scan_skip_5_limit_20000 FROM pdb_cypher('MATCH (n:W145P) RETURN n.v AS v SKIP 5 LIMIT 20000') AS x;
SELECT count(*) AS scan_skip_5_limit_3 FROM pdb_cypher('MATCH (n:W145P) RETURN n.v AS v SKIP 5 LIMIT 3') AS x;
SELECT * FROM pdb_cypher('MATCH (n:W145P) RETURN n.v AS v ORDER BY n.v SKIP 5 LIMIT 3');
SELECT * FROM pdb_cypher('MATCH (n:W145P) RETURN n.v AS v ORDER BY n.v DESC LIMIT 2');
-- plans: the exact chain carries the limit (and the offset); the aggregate and the distinct do not
SELECT x->>'plan' ~ 'ScanNodes\(n:W145P \[limit=20000\]' AS scan_limit_pushed FROM pdb_cypher('EXPLAIN MATCH (n:W145P) RETURN n.v AS v LIMIT 20000') AS x;
SELECT x->>'plan' ~ 'ScanNodes\(n:W145P \[limit=20000\] \[offset=5\]' AS scan_offset_pushed FROM pdb_cypher('EXPLAIN MATCH (n:W145P) RETURN n.v AS v SKIP 5 LIMIT 20000') AS x;
SELECT x->>'plan' !~ 'limit=' AS aggregate_scan_unlimited FROM pdb_cypher('EXPLAIN MATCH (n:W145P) RETURN max(n.v) AS mx LIMIT 1') AS x;
SELECT x->>'plan' !~ 'limit=' AS distinct_scan_unlimited FROM pdb_cypher('EXPLAIN MATCH (n:W145P) RETURN DISTINCT n.b AS b LIMIT 3') AS x;
SELECT x->>'plan' !~ 'limit=' AS expand_below_distinct_unlimited FROM pdb_cypher('EXPLAIN MATCH (h:W145P {v: 1})-[:W145K]->(f) RETURN DISTINCT f.b AS b LIMIT 3') AS x;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W145K';
DELETE FROM pdb_nodes WHERE node_type = 'W145P';
SELECT public.test_store_build() IS NOT NULL AS cp130_cleanup_rebuild;

-- ============================================================================
-- A single-label scan with a pushed scalar
-- equality on a label at most plexaridb.scan_probe_max_label_rows chooses
-- its plan by a bounded probe -- the label's first K rows filtered by the
-- ->> forms: a full page answers a pushed LIMIT, an unlimited scan whose
-- probe hit rate reaches plexaridb.scan_probe_min_hit_pct takes the
-- label-filter form, and anything else runs the GIN containment SQL.  Rows
-- are identical every way; pdb_scan_probes() / pdb_scan_probe_hits()
-- show which way ran.  W146P: 3,000 nodes, b = one of five strings by
-- v % 5 (frequent), ip = 'rare' on one node, n = v % 7 with one 5.0 and
-- one string, flag alternating; W146Q: 10 nodes for the label-size
-- limit.  Every answer is checked with the switch on and off, and so is
-- each shape's change in the counters.
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_type IN ('W146P', 'W146Q');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 933000+g, 'W146P', ARRAY['W146P'],
       jsonb_build_object('v', g, 'b', (ARRAY['ie','ff','cr','sa','op'])[(g % 5) + 1],
                          'ip', CASE WHEN g = 7 THEN 'rare' ELSE 'x' END,
                          'n', CASE WHEN g = 12 THEN 5.0::numeric ELSE (g % 7)::numeric END,
                          'flag', g % 2 = 0)
FROM generate_series(1,3000) g;
-- A string where the others hold numbers: the label-filter scan compares
-- every row of the label, so it must compare as jsonb and never cast.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (936001, 'W146P', ARRAY['W146P'], '{"v": 3001, "b": "xx", "ip": "x", "n": "str", "flag": false}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 936900+g, 'W146Q', ARRAY['W146Q'], jsonb_build_object('q', CASE WHEN g <= 6 THEN 'yes' ELSE 'no' END)
FROM generate_series(1,10) g;
SELECT public.test_store_build() AS cp131_built;
CREATE TEMP TABLE w146_c AS SELECT pdb_scan_probes() AS p, pdb_scan_probe_hits() AS h;
CREATE OR REPLACE FUNCTION pg_temp.w146_delta() RETURNS TABLE(probes bigint, hits bigint) LANGUAGE sql AS
$$ UPDATE w146_c SET p = pdb_scan_probes(), h = pdb_scan_probe_hits() RETURNING pdb_scan_probes() - (SELECT p FROM w146_c), pdb_scan_probe_hits() - (SELECT h FROM w146_c) $$;
CREATE OR REPLACE FUNCTION pg_temp.w146_take() RETURNS TABLE(probes bigint, hits bigint) LANGUAGE plpgsql AS
$$ DECLARE np bigint; nh bigint; BEGIN
   SELECT pdb_scan_probes() - p, pdb_scan_probe_hits() - h INTO np, nh FROM w146_c;
   UPDATE w146_c SET p = pdb_scan_probes(), h = pdb_scan_probe_hits();
   RETURN QUERY SELECT np, nh; END $$;
SET plexaridb.scan_probe = on;
-- frequent value: a page from the probe, the unlimited scan from the label-filter form
SELECT count(*) AS page, bool_and(x->>'b' = 'sa') AS all_match FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN n.b AS b LIMIT 100') AS x;
SELECT * FROM pg_temp.w146_take();
SELECT count(*) AS all_sa, bool_and(x->>'b' = 'sa') AS all_match FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN n.b AS b') AS x;
SELECT * FROM pg_temp.w146_take();
SELECT count(*) AS page_after_skip FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN n.v AS v SKIP 10 LIMIT 100') AS x;
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN count(n) AS c, sum(n.v) AS s');
SELECT * FROM pg_temp.w146_take();
-- the inline map, two equalities, an equality beside a range
SELECT count(*) AS inline_page, bool_and(x->>'b' = 'sa') AS all_match FROM pdb_cypher('MATCH (n:W146P {b: "sa"}) RETURN n.b AS b LIMIT 100') AS x;
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P {b: "sa", flag: true}) RETURN count(n) AS c');
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" AND n.flag = true RETURN count(n) AS c');
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" AND n.v > 2500 RETURN count(n) AS c, min(n.v) AS mn');
SELECT * FROM pg_temp.w146_take();
-- rare and absent values: the probe falls back to containment
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.ip = "rare" RETURN n.v AS v LIMIT 10');
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.ip = "rare" RETURN n.v AS v');
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P {b: "zz"}) RETURN count(n) AS c');
SELECT * FROM pg_temp.w146_take();
-- numeric (5 and the stored 5.0), boolean, and a parameter
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.n = 5 RETURN count(n) AS c, count(CASE WHEN n.v = 12 THEN 1 END) AS has_5_0');
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P {n: 5}) RETURN count(n) AS c');
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.flag = true RETURN count(n) AS c');
SELECT * FROM pg_temp.w146_take();
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = $b RETURN count(n) AS c', '{"b": "sa"}');
SELECT * FROM pg_temp.w146_take();
-- An id in the map takes the lookup by id, never the probe.
SELECT * FROM pdb_cypher('MATCH (n:W146P {id: 933005, b: "op"}) RETURN n.v AS v');
SELECT * FROM pg_temp.w146_take();
-- The label-size limit, lowered below W146P's size: W146P no longer
-- probes, and W146Q still does.
SET plexaridb.scan_probe_max_label_rows = 100;
SELECT count(*) AS gated_page FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN n.b AS b LIMIT 100') AS x;
SELECT * FROM pg_temp.w146_take();
SELECT count(*) AS small_label_page FROM pdb_cypher('MATCH (n:W146Q) WHERE n.q = "yes" RETURN n.q AS q LIMIT 3') AS x;
SELECT * FROM pg_temp.w146_take();
SELECT count(*) AS small_label_all FROM pdb_cypher('MATCH (n:W146Q) WHERE n.q = "yes" RETURN n.q AS q') AS x;
SELECT * FROM pg_temp.w146_take();
RESET plexaridb.scan_probe_max_label_rows;
-- the switch off: the same answers, no probes
SET plexaridb.scan_probe = off;
SELECT count(*) AS page, bool_and(x->>'b' = 'sa') AS all_match FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN n.b AS b LIMIT 100') AS x;
SELECT count(*) AS all_sa, bool_and(x->>'b' = 'sa') AS all_match FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN n.b AS b') AS x;
SELECT count(*) AS page_after_skip FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN n.v AS v SKIP 10 LIMIT 100') AS x;
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" RETURN count(n) AS c, sum(n.v) AS s');
SELECT count(*) AS inline_page, bool_and(x->>'b' = 'sa') AS all_match FROM pdb_cypher('MATCH (n:W146P {b: "sa"}) RETURN n.b AS b LIMIT 100') AS x;
SELECT * FROM pdb_cypher('MATCH (n:W146P {b: "sa", flag: true}) RETURN count(n) AS c');
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" AND n.flag = true RETURN count(n) AS c');
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = "sa" AND n.v > 2500 RETURN count(n) AS c, min(n.v) AS mn');
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.ip = "rare" RETURN n.v AS v LIMIT 10');
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.ip = "rare" RETURN n.v AS v');
SELECT * FROM pdb_cypher('MATCH (n:W146P {b: "zz"}) RETURN count(n) AS c');
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.n = 5 RETURN count(n) AS c, count(CASE WHEN n.v = 12 THEN 1 END) AS has_5_0');
SELECT * FROM pdb_cypher('MATCH (n:W146P {n: 5}) RETURN count(n) AS c');
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.flag = true RETURN count(n) AS c');
SELECT * FROM pdb_cypher('MATCH (n:W146P) WHERE n.b = $b RETURN count(n) AS c', '{"b": "sa"}');
SELECT * FROM pdb_cypher('MATCH (n:W146P {id: 933005, b: "op"}) RETURN n.v AS v');
SELECT count(*) AS small_label_all FROM pdb_cypher('MATCH (n:W146Q) WHERE n.q = "yes" RETURN n.q AS q') AS x;
SELECT * FROM pg_temp.w146_take();
RESET plexaridb.scan_probe;
DROP TABLE w146_c;
-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type IN ('W146P', 'W146Q');
SELECT public.test_store_build() IS NOT NULL AS cp131_cleanup_rebuild;

-- ============================================================================
-- A label that a node of another type carries cannot be elided.  Label
-- elision reads "the nodes of type L" for (n:L), which is exact only when
-- the nodes carrying L are exactly the nodes of type L: every node of
-- type L carries exactly {L}, and no node of another type carries L.  A
-- build that checked only the first half would miss the type-M node
-- labelled L below, and the count would say 1 where the table holds 2.
-- ============================================================================
SET plexaridb.expand_csr_topology = on;
SET plexaridb.count_store_paths = on;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (890301, 'CP132L', ARRAY['CP132L'], '{}'),
  (890302, 'CP132M', ARRAY['CP132M', 'CP132L'], '{}');
SELECT public.test_store_build() IS NOT NULL AS cp132_built;
-- The label cannot be elided: the count store declines and the SQL path
-- counts both nodes.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP132L) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp132_foreign_label_hits;
-- The set-returning function's destination-type argument refuses it, as
-- it refuses the type-M node's own label, which that node's extra label
-- makes unclean.
SELECT count(*) FROM pdb_csr_expand(ARRAY[890301]::bigint[], NULL, 0, 'CP132L');
SELECT count(*) FROM pdb_csr_expand(ARRAY[890301]::bigint[], NULL, 0, 'CP132M');
-- Once no other type carries it, the label can be elided again.
UPDATE pdb_nodes SET node_labels = ARRAY['CP132M'] WHERE node_id = 890302;
SELECT public.test_store_build() IS NOT NULL AS cp132_rebuilt;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (n:CP132L) RETURN count(n) AS c');
SELECT pdb_count_store_hits() AS cp132_clean_hits;
-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type IN ('CP132L', 'CP132M');
SELECT public.test_store_build() IS NOT NULL AS cp132_cleanup_rebuild;

-- ============================================================================
-- Variable-length walks at their limits.
--  1. An ungrouped count over an empty input is one row of 0, from the
--     aggregate pushdown too.
--  2. A *0.. walk's start node is a destination on its zero-length path,
--     whether or not a closed trail also reaches it; the count store's
--     level-by-level walk must emit it either way.
--  3. A pushed-down edge quantifier decides the zero-length row over its
--     empty list.  A row left undecided would go back through the Filter,
--     which reads the relationship lists that the verdicts from the hot
--     pairs leave unbuilt, and would be dropped.
-- Each shape is checked at the defaults and with each fast path's switch
-- off, against SQL over the edges.  Persons 1..6 (CP133P): 1 has no
-- outgoing CP133K; 5 starts a walk without a closed trail; the trails
-- into 2 carry w (one edge without it gives an unknown verdict).
-- ============================================================================
SET client_min_messages = warning;
SELECT pdb_store_register_hot_edge_property('w', 'CP133K');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 891330 + g, 'CP133P', ARRAY['CP133P'], jsonb_build_object('id', g)
FROM generate_series(1, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (891340, 'CP133T', ARRAY['CP133T'], '{"id": 40}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
  (891351, 891333, 891332, 'CP133K', '{"w": 1}'),
  (891352, 891334, 891332, 'CP133K', '{"w": 5}'),
  (891353, 891335, 891333, 'CP133K', '{"w": 1}'),
  (891354, 891335, 891334, 'CP133K', '{}'),
  (891355, 891332, 891333, 'CP133K', '{"w": 3}'),
  (891356, 891332, 891331, 'CP133K', '{"w": 1}'),
  (891357, 891336, 891335, 'CP133K', '{"w": 0}'),
  (891358, 891333, 891340, 'CP133L', '{}');
SELECT public.test_store_build() IS NOT NULL AS cp133_built;
SET client_min_messages = notice;

-- the trails into person 2 of zero to two CP133K edges, each with its
-- quantifier verdicts over w < 2 (true, false, unknown counts)
CREATE TEMP TABLE cp133_in AS
WITH e AS (
  SELECT edge_id, from_node, to_node,
         CASE WHEN properties ? 'w' THEN ((properties->>'w')::int < 2) END AS v
  FROM pdb_edges WHERE edge_type = 'CP133K'),
t AS (
  SELECT 891332::bigint AS b, 0 AS nt, 0 AS nf, 0 AS nu
  UNION ALL
  SELECT e1.from_node, (e1.v IS TRUE)::int, (e1.v IS FALSE)::int, (e1.v IS NULL)::int
  FROM e e1 WHERE e1.to_node = 891332
  UNION ALL
  SELECT e2.from_node,
         (e1.v IS TRUE)::int + (e2.v IS TRUE)::int,
         (e1.v IS FALSE)::int + (e2.v IS FALSE)::int,
         (e1.v IS NULL)::int + (e2.v IS NULL)::int
  FROM e e1 JOIN e e2 ON e2.to_node = e1.from_node AND e2.edge_id <> e1.edge_id
  WHERE e1.to_node = 891332)
SELECT * FROM t;
-- the destinations of person 5's directed trails of zero to two edges
CREATE TEMP TABLE cp133_out AS
SELECT 891335::bigint AS b
UNION ALL
SELECT to_node FROM pdb_edges WHERE edge_type = 'CP133K' AND from_node = 891335
UNION ALL
SELECT e2.to_node FROM pdb_edges e1 JOIN pdb_edges e2
  ON e2.from_node = e1.to_node AND e2.edge_type = 'CP133K' AND e2.edge_id <> e1.edge_id
WHERE e1.edge_type = 'CP133K' AND e1.from_node = 891335;

CREATE TEMP TABLE cp133 (setting text, shape text, got text, want text);
CREATE FUNCTION cp133_run(setting text) RETURNS void LANGUAGE plpgsql AS $F$
DECLARE q text;
BEGIN
  -- 1. empty input: person 1 has no outgoing CP133K
  FOREACH q IN ARRAY ARRAY['count(*)', 'count(c)', 'count(DISTINCT c)'] LOOP
    INSERT INTO cp133 SELECT setting, 'empty ' || q,
      (SELECT string_agg(r->>'n', ',') FROM pdb_cypher(format(
        'MATCH (a:CP133P {id: 1})-[:CP133K*1..3]->(b)-[:CP133L]->(c) RETURN %s AS n', q)) r),
      '0';
  END LOOP;
  INSERT INTO cp133 SELECT setting, 'empty one-hop count(c)',
    (SELECT string_agg(r->>'n', ',') FROM pdb_cypher(
      'MATCH (a:CP133P {id: 1})-[:CP133K*1..1]->(f:CP133P)-[:CP133L]->(c) RETURN count(c) AS n') r),
    '0';
  INSERT INTO cp133 SELECT setting, 'empty grouped',
    (SELECT count(*)::text FROM pdb_cypher(
      'MATCH (a:CP133P {id: 1})-[:CP133K*1..3]->(b)-[:CP133L]->(c) RETURN a.id AS k, count(*) AS n') r),
    '0';
  -- 2. the start node on its zero-length path
  INSERT INTO cp133 SELECT setting, 'zero-length count(DISTINCT b)',
    (SELECT r->>'n' FROM pdb_cypher(
      'MATCH (a:CP133P {id: 5})-[:CP133K*0..2]->(b) RETURN count(DISTINCT b) AS n') r),
    (SELECT count(DISTINCT b)::text FROM cp133_out);
  -- 3. the quantifiers over the zero-length row and the longer trails
  INSERT INTO cp133 SELECT setting, 'quantifier ' || qf,
    (SELECT r->>'n' FROM pdb_cypher(format(
      'MATCH (a:CP133P {id: 2})<-[r:CP133K*0..2]-(b:CP133P) WHERE %s(e IN r WHERE e.w < 2) RETURN count(*) AS n', qf)) r),
    (SELECT count(*)::text FROM cp133_in WHERE CASE qf
       WHEN 'any' THEN nt > 0
       WHEN 'all' THEN nf = 0 AND nu = 0
       WHEN 'none' THEN nt = 0 AND nu = 0
       WHEN 'single' THEN nt = 1 AND nu = 0 END)
  FROM unnest(ARRAY['any', 'all', 'none', 'single']) qf;
  INSERT INTO cp133 SELECT setting, 'quantifier any rows',
    (SELECT string_agg(r->>'id', ',' ORDER BY (r->>'id')::int) FROM pdb_cypher(
      'MATCH (a:CP133P {id: 2})<-[r:CP133K*0..2]-(b:CP133P) WHERE any(e IN r WHERE e.w < 2) RETURN b.id AS id') r),
    (SELECT string_agg((b - 891330)::text, ',' ORDER BY b) FROM cp133_in WHERE nt > 0);
END $F$;
DO $D$
DECLARE s text;
BEGIN
  PERFORM cp133_run('defaults');
  FOREACH s IN ARRAY ARRAY['count_store_paths', 'expand_csr_topology',
                           'exec_native_chain', 'native_edge_verdicts',
                           'push_edge_quantifier', 'optimizer_column_pruning'] LOOP
    PERFORM set_config('plexaridb.' || s, 'off', true);
    PERFORM cp133_run(s || ' off');
    PERFORM set_config('plexaridb.' || s, 'on', true);
  END LOOP;
END $D$;
-- Every shape matches SQL at every setting.
SELECT shape, min(want) AS want, count(*) AS settings,
       count(*) FILTER (WHERE got IS NOT DISTINCT FROM want) AS matching
FROM cp133 GROUP BY shape ORDER BY shape COLLATE "C";
SELECT setting, shape, got, want FROM cp133
WHERE got IS DISTINCT FROM want ORDER BY setting, shape;

-- With a write pending, the count store declines, and the empty count is
-- still one row of 0.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
  (891359, 891336, 891334, 'CP133K', '{"w": 9}');
SELECT r->>'n' AS cp133_pending_empty_count
FROM pdb_cypher('MATCH (a:CP133P {id: 1})-[:CP133K*1..3]->(b)-[:CP133L]->(c) RETURN count(*) AS n') r;

-- Cleanup (scoped)
DROP FUNCTION cp133_run(text);
DELETE FROM pdb_edges WHERE edge_type IN ('CP133K', 'CP133L');
DELETE FROM pdb_nodes WHERE node_type IN ('CP133P', 'CP133T');
SELECT public.test_store_build() IS NOT NULL AS cp133_cleanup_rebuild;

-- ============================================================================
-- A count fast path renders or declines every constraint on the hop it
-- counts.  The planner moves a predicate into the Expand it constrains
-- and drops the Filter, so a fast path that does not read that field
-- would count as if the predicate were absent: the degree count would
-- give every neighbour for a per-node count of neighbours passing a
-- WHERE, and the match count would ignore an id(b) IN pdb_sql(...)
-- subquery.  Each shape runs at the defaults and with count_store_paths
-- off, against SQL over the edges.  Persons 1..12 (CP134P): each knows
-- the next one to three (mod 12).
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 891400 + g, 'CP134P', ARRAY['CP134P'],
       jsonb_build_object('id', g, 'k', g % 3, 'f', g * 1.5,
                          'tags', jsonb_build_array(g % 4, 7),
                          'name', CASE WHEN g % 2 = 0 THEN 'ann' ELSE 'bob' END || g)
FROM generate_series(1, 12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 891500 + g * 10 + d, 891400 + g, 891400 + ((g + d - 1) % 12) + 1, 'CP134K'
FROM generate_series(1, 12) g, generate_series(1, 1 + g % 3) d;
SELECT public.test_store_build() IS NOT NULL AS cp134_built;
SET client_min_messages = notice;

-- (name, Cypher predicate on n); the expected counts below spell each in SQL.
CREATE TEMP TABLE cp134_pred (name text, cy text);
INSERT INTO cp134_pred VALUES
  ('equality',    'n.k = 1'),
  ('range',       'n.f > 9.0'),
  ('list member', '1 IN n.tags'),
  ('starts with', $$n.name STARTS WITH 'a'$$),
  ('in a list',   'n.k IN [0, 2]');
-- For each person a, the in-neighbours n passing each predicate.
CREATE TEMP TABLE cp134_truth AS
SELECT pr.name, (a.properties->>'id')::int AS id, count(*) AS c
FROM cp134_pred pr
CROSS JOIN pdb_edges e
JOIN pdb_nodes a ON a.node_id = e.to_node
JOIN LATERAL (SELECT properties AS p FROM pdb_nodes WHERE node_id = e.from_node) n ON true
WHERE e.edge_type = 'CP134K'
  AND CASE pr.name
        WHEN 'equality'    THEN (n.p->>'k')::int = 1
        WHEN 'range'       THEN (n.p->>'f')::numeric > 9.0
        WHEN 'list member' THEN n.p->'tags' @> '1'
        WHEN 'starts with' THEN n.p->>'name' LIKE 'a%'
        WHEN 'in a list'   THEN (n.p->>'k')::int IN (0, 2) END
GROUP BY 1, 2;

CREATE TEMP TABLE cp134 (setting text, shape text, got text, want text);
CREATE FUNCTION cp134_run(setting text) RETURNS void LANGUAGE plpgsql AS $F$
DECLARE pr record;
BEGIN
  FOR pr IN SELECT * FROM cp134_pred LOOP
    -- grouped by a property of the source
    INSERT INTO cp134 SELECT setting, pr.name || ' by a.id',
      (SELECT string_agg((r->>'id') || ':' || (r->>'c'), ',' ORDER BY (r->>'id')::int)
       FROM pdb_cypher(format('MATCH (a:CP134P)<-[:CP134K]-(n:CP134P) WHERE %s RETURN a.id AS id, count(n) AS c', pr.cy)) r),
      (SELECT string_agg(id || ':' || c, ',' ORDER BY id) FROM cp134_truth t WHERE t.name = pr.name);
    -- the top three by key, in the ORDER BY ... LIMIT form
    INSERT INTO cp134 SELECT setting, pr.name || ' top 3',
      (SELECT string_agg((r->>'id') || ':' || (r->>'c'), ',' ORDER BY (r->>'id')::int DESC)
       FROM pdb_cypher(format('MATCH (a:CP134P)<-[:CP134K]-(n:CP134P) WHERE %s WITH a, count(n) AS c ORDER BY a.id DESC LIMIT 3 RETURN a.id AS id, c', pr.cy)) r),
      (SELECT string_agg(id || ':' || c, ',' ORDER BY id DESC)
       FROM (SELECT * FROM cp134_truth t WHERE t.name = pr.name ORDER BY id DESC LIMIT 3) x);
    -- grouped by id(a), which the degree count answers by node id
    INSERT INTO cp134 SELECT setting, pr.name || ' by id(a)',
      (SELECT string_agg(((r->>'id')::bigint - 891400) || ':' || (r->>'c'), ',' ORDER BY (r->>'id')::bigint)
       FROM pdb_cypher(format('MATCH (a:CP134P)<-[:CP134K]-(n:CP134P) WHERE %s RETURN id(a) AS id, count(n) AS c', pr.cy)) r),
      (SELECT string_agg(id || ':' || c, ',' ORDER BY id) FROM cp134_truth t WHERE t.name = pr.name);
  END LOOP;
  -- an inline property on the neighbour
  INSERT INTO cp134 SELECT setting, 'inline by a.id',
    (SELECT string_agg((r->>'id') || ':' || (r->>'c'), ',' ORDER BY (r->>'id')::int)
     FROM pdb_cypher('MATCH (a:CP134P)<-[:CP134K]-(n:CP134P {k: 1}) RETURN a.id AS id, count(n) AS c') r),
    (SELECT string_agg(id || ':' || c, ',' ORDER BY id) FROM cp134_truth t WHERE t.name = 'equality');
  -- an id subquery on the destination: ungrouped and grouped
  INSERT INTO cp134 SELECT setting, 'id subquery count',
    (SELECT r->>'n' FROM pdb_cypher(
      $$MATCH (a:CP134P)-[:CP134K]->(b) WHERE id(b) IN pdb_sql('SELECT 891401 UNION SELECT 891402') RETURN count(*) AS n$$) r),
    (SELECT count(*)::text FROM pdb_edges WHERE edge_type = 'CP134K' AND to_node IN (891401, 891402));
  INSERT INTO cp134 SELECT setting, 'id subquery by a.id',
    (SELECT string_agg((r->>'id') || ':' || (r->>'c'), ',' ORDER BY (r->>'id')::int) FROM pdb_cypher(
      $$MATCH (a:CP134P)-[:CP134K]->(b) WHERE id(b) IN pdb_sql('SELECT 891401 UNION SELECT 891402') RETURN a.id AS id, count(b) AS c$$) r),
    (SELECT string_agg(id || ':' || c, ',' ORDER BY id) FROM (
       SELECT from_node - 891400 AS id, count(*) AS c FROM pdb_edges
       WHERE edge_type = 'CP134K' AND to_node IN (891401, 891402) GROUP BY 1) x);
END $F$;
DO $D$
BEGIN
  PERFORM cp134_run('defaults');
  PERFORM set_config('plexaridb.count_store_paths', 'off', true);
  PERFORM cp134_run('count_store_paths off');
END $D$;
SELECT shape, count(*) AS settings,
       count(*) FILTER (WHERE got IS NOT DISTINCT FROM want) AS matching
FROM cp134 GROUP BY shape ORDER BY shape;
SELECT setting, shape, got, want FROM cp134
WHERE got IS DISTINCT FROM want ORDER BY setting, shape;

-- Cleanup (scoped)
DROP FUNCTION cp134_run(text);
DELETE FROM pdb_edges WHERE edge_type = 'CP134K';
DELETE FROM pdb_nodes WHERE node_type = 'CP134P';
SELECT public.test_store_build() IS NOT NULL AS cp134_cleanup_rebuild;

-- ============================================================================
-- A count fast path keeps a pattern predicate.  The planner moves
-- NOT (a)-[:R]->() into the scan or the Expand it constrains, as an
-- anti-join, and drops it from the WHERE.  A fast path that read the
-- label's extent, or rendered the scan by its other filters, would count
-- every node: count(*) would give 12 where 7, and grouped 3, 3, 3, 3
-- where 2, 1, 2, 2; the degree and top-degree counts would count the
-- hops of nodes the pattern keeps out; a PointGet by id would return the
-- node anyway; and the multi-hop collapse and the native chain would
-- keep a middle node the pattern keeps out.  An undirected Expand must
-- test the anti-join on the start of a row read the other way round, and
-- an undirected pattern with an end label must test the label on the
-- node at the far end, not on the node itself when the edge points at
-- it; otherwise a plain match keeps rows it should not.
-- Each shape runs at the defaults, with count_store_paths off and with
-- expand_csr_topology off, on edges the store has not built and on a
-- built store, against the same shape with the predicate evaluated per
-- row (optimizer_predicate_pushdown off); some shapes also carry the
-- expected answer.
-- Persons 1..12 (CP135P, born = i % 4); 1..5 live in a city (CP135L);
-- each knows the next (i % 3) persons (CP135K); cities 1..5 point at
-- persons 7..11 (CP135F).
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 891600 + g, 'CP135P', ARRAY['CP135P'], jsonb_build_object('i', g, 'born', g % 4)
FROM generate_series(1, 12) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 891620 + g, 'CP135C', ARRAY['CP135C'], jsonb_build_object('i', g)
FROM generate_series(1, 5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 891700 + g, 891600 + g, 891620 + g, 'CP135L' FROM generate_series(1, 5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 891710 + g * 3 + d, 891600 + g, 891600 + g + d, 'CP135K'
FROM generate_series(1, 12) g, generate_series(1, 2) d
WHERE d <= g % 3 AND g + d <= 12;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 891760 + g, 891620 + g, 891606 + g, 'CP135F' FROM generate_series(1, 5) g;
SET client_min_messages = notice;

-- (n, shape, Cypher, the expected answer or NULL)
CREATE TEMP TABLE cp135_shape (n int, shape text, q text, pinned text);
INSERT INTO cp135_shape VALUES
 (1,  'count(*)', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() RETURN count(*) AS n', '{"n": 7}'),
 (2,  'count(a)', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() RETURN count(a) AS n', '{"n": 7}'),
 (3,  'two counts', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() RETURN count(*) AS n, count(a) AS m', NULL),
 (4,  'grouped', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() RETURN a.born AS b, count(*) AS n',
      '{"b": 0, "n": 2} {"b": 1, "n": 1} {"b": 2, "n": 2} {"b": 3, "n": 2}'),
 (5,  'grouped, ordered and limited', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() RETURN a.born AS b, count(*) AS n ORDER BY n DESC, b LIMIT 2', NULL),
 (6,  'incoming', 'MATCH (a:CP135P) WHERE NOT (a)<-[:CP135F]-() RETURN count(*) AS n', '{"n": 7}'),
 (7,  'undirected', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]-() RETURN count(*) AS n', NULL),
 (8,  'end label', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->(:CP135C) RETURN count(*) AS n', NULL),
 (9,  'end label no node has', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->(:CP135P) RETURN count(*) AS n', '{"n": 12}'),
 (10, 'NOT EXISTS', 'MATCH (a:CP135P) WHERE NOT EXISTS { (a)-[:CP135L]->() } RETURN count(*) AS n', NULL),
 (11, 'positive', 'MATCH (a:CP135P) WHERE (a)-[:CP135L]->() RETURN count(*) AS n', '{"n": 5}'),
 (12, 'positive, grouped', 'MATCH (a:CP135P) WHERE (a)-[:CP135L]->() RETURN a.born AS b, count(*) AS n', NULL),
 (13, 'inline map', 'MATCH (a:CP135P {born: 1}) WHERE NOT (a)-[:CP135L]->() RETURN count(*) AS n', '{"n": 1}'),
 (14, 'a pushed WHERE', 'MATCH (a:CP135P) WHERE a.i > 3 AND NOT (a)-[:CP135L]->() RETURN count(*) AS n', NULL),
 (15, 'two patterns', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() AND NOT (a)<-[:CP135F]-() RETURN count(*) AS n', '{"n": 2}'),
 (16, 'two patterns, grouped', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() AND NOT (a)-[:CP135K]->() RETURN a.born AS b, count(*) AS n', NULL),
 (17, 'a label group', 'MATCH (a:CP135P|CP135C) WHERE NOT (a)-[:CP135L]->() RETURN count(*) AS n', NULL),
 (18, 'count(DISTINCT a.born)', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() RETURN count(DISTINCT a.born) AS n', NULL),
 (19, 'through WITH', 'MATCH (a:CP135P) WHERE NOT (a)-[:CP135L]->() WITH a RETURN count(*) AS n', NULL),
 (20, 'hop, on the start', 'MATCH (a:CP135P)-[:CP135K]->(b) WHERE NOT (a)-[:CP135L]->() RETURN count(*) AS n', NULL),
 (21, 'hop, on the end', 'MATCH (a:CP135P)-[:CP135K]->(b) WHERE NOT (b)-[:CP135L]->() RETURN count(*) AS n', NULL),
 (22, 'hop grouped by a.born, on the start', 'MATCH (a:CP135P)-[:CP135K]->(b) WHERE NOT (a)-[:CP135L]->() RETURN a.born AS k, count(b) AS n',
      '{"k": 0, "n": 2} {"k": 2, "n": 1} {"k": 3, "n": 2}'),
 (23, 'hop grouped by a, on the start', 'MATCH (a:CP135P)-[:CP135K]->(b) WHERE NOT (a)-[:CP135L]->() RETURN a.i AS k, count(b) AS n', NULL),
 (24, 'hop grouped by id(a), on the start', 'MATCH (a:CP135P)-[:CP135K]->(b) WHERE NOT (a)-[:CP135L]->() RETURN id(a) - 891600 AS k, count(*) AS n', NULL),
 (25, 'hop grouped by a.born, on the end', 'MATCH (a:CP135P)-[:CP135K]->(b) WHERE NOT (b)-[:CP135L]->() RETURN a.born AS k, count(*) AS n', NULL),
 (26, 'hop grouped by b.born, on the end', 'MATCH (a:CP135P)-[:CP135K]->(b) WHERE NOT (b)-[:CP135L]->() RETURN b.born AS k, count(a) AS n', NULL),
 (27, 'incoming hop, on the start', 'MATCH (a:CP135P)<-[:CP135K]-(b) WHERE NOT (a)-[:CP135L]->() RETURN count(b) AS n', NULL),
 (28, 'top degrees', 'MATCH (a:CP135P)-[r:CP135K]->(m) WHERE NOT (a)-[:CP135L]->() WITH a, count(r) AS c ORDER BY c DESC LIMIT 2 RETURN c', NULL),
 (29, 'top degree, the node', 'MATCH (a:CP135P)-[r:CP135K]->(m) WHERE NOT (a)-[:CP135L]->() RETURN a.i AS a, count(r) AS c ORDER BY c DESC LIMIT 1',
      '{"a": 8, "c": 2}'),
 (30, 'top degrees, an id list', 'MATCH (a:CP135P)-[r:CP135K]->(m) WHERE id(a) IN [891602, 891607] WITH a, count(r) AS c ORDER BY c DESC LIMIT 2 RETURN c', NULL),
 (31, 'top degrees, a label group', 'MATCH (a:CP135P|CP135C)-[r:CP135K]->(m) WITH a, count(r) AS c ORDER BY c DESC LIMIT 3 RETURN c', NULL),
 (32, 'top degree, an inline map', 'MATCH (a:CP135P {born: 3})-[r:CP135K]->(m) RETURN a.i AS a, count(r) AS c ORDER BY c DESC LIMIT 1', NULL),
 (33, 'undirected hop, on the end', 'MATCH (a:CP135P)-[:CP135K]-(b) WHERE NOT (b)-[:CP135L]->() RETURN count(*) AS n', '{"n": 12}'),
 (34, 'undirected hop, its rows', 'MATCH (a:CP135P)-[:CP135K]-(b) WHERE NOT (b)-[:CP135L]->() RETURN a.i AS a, b.i AS b', NULL),
 (35, 'undirected hop, an end label', 'MATCH (a:CP135P)-[:CP135K]-(b:CP135P) WHERE NOT (b)-[:CP135L]->() RETURN a.born AS k, count(*) AS n', NULL),
 (36, 'undirected hop, incoming pattern', 'MATCH (a:CP135P)-[:CP135K]-(b) WHERE NOT (b)<-[:CP135F]-() RETURN count(*) AS n', NULL),
 (37, 'OPTIONAL MATCH, on the end', 'MATCH (a:CP135P) OPTIONAL MATCH (a)-[:CP135K]->(b) WHERE NOT (b)-[:CP135L]->() RETURN count(b) AS n', NULL),
 (38, 'an OR with the pattern', 'MATCH (a:CP135P) WHERE (a)-[:CP135L]->() OR a.i = 12 RETURN count(*) AS n', '{"n": 6}'),
 (39, 'undirected pattern, an end label', 'MATCH (c:CP135C) WHERE NOT (c)-[:CP135L]-(:CP135P) RETURN count(*) AS n', '{"n": 0}'),
 (40, 'undirected pattern, an end label, its rows', 'MATCH (c:CP135C) WHERE NOT (c)-[:CP135L]-(:CP135P) RETURN c.i AS i', 'none'),
 (41, 'hop, an undirected pattern with an end label on the end', 'MATCH (a:CP135P)-[:CP135L]->(c) WHERE NOT EXISTS { (c)-[:CP135L]-(:CP135P) } RETURN a.born AS k, count(*) AS n', 'none'),
 (42, 'an id lookup, counted', 'MATCH (a) WHERE id(a) = 891602 AND NOT (a)-[:CP135L]->() RETURN count(*) AS n', '{"n": 0}'),
 (43, 'an id lookup, its row', 'MATCH (a) WHERE id(a) = 891602 AND NOT (a)-[:CP135L]->() RETURN a.i AS i', 'none'),
 (44, 'two hops, the middle', 'MATCH (a:CP135P)-[:CP135K]->(b)-[:CP135K]->(c) WHERE NOT (b)-[:CP135L]->() RETURN count(*) AS n', '{"n": 5}'),
 (45, 'two hops, the middle, anchored', 'MATCH (a:CP135P)-[:CP135K]->(b)-[:CP135K]->(c) WHERE id(a) = 891601 AND NOT (b)-[:CP135L]->() RETURN c.i AS c', 'none'),
 (46, 'two hops, the middle, its rows', 'MATCH (a:CP135P)-[:CP135K]->(b)-[:CP135K]->(c) WHERE NOT (b)-[:CP135L]->() RETURN b.i AS b, c.i AS c', NULL),
 (47, 'three hops, the second node', 'MATCH (a:CP135P)-[:CP135K]->(b)-[:CP135K]->(m)-[:CP135K]->(c) WHERE id(a) = 891602 AND NOT (b)-[:CP135L]->() RETURN count(*) AS n', '{"n": 0}'),
 (48, 'two hops, an incoming pattern on the end', 'MATCH (a:CP135P)-[:CP135K]->(b)-[:CP135K]->(c) WHERE NOT (c)<-[:CP135F]-() RETURN count(*) AS n', NULL);

CREATE FUNCTION cp135_bag(q text) RETURNS text LANGUAGE plpgsql AS $F$
DECLARE a text;
BEGIN
  SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), 'none') INTO a FROM pdb_cypher(q) r;
  RETURN a;
EXCEPTION WHEN others THEN
  RETURN 'error: ' || SQLERRM;
END $F$;
CREATE TEMP TABLE cp135 (store text, setting text, n int, got text);
CREATE FUNCTION cp135_run(store text) RETURNS void LANGUAGE plpgsql AS $F$
DECLARE s text;
BEGIN
  INSERT INTO cp135 SELECT store, 'defaults', n, cp135_bag(q) FROM cp135_shape;
  FOREACH s IN ARRAY ARRAY['count_store_paths', 'expand_csr_topology',
                           'optimizer_predicate_pushdown'] LOOP
    PERFORM set_config('plexaridb.' || s, 'off', false);
    INSERT INTO cp135
    SELECT store, CASE s WHEN 'optimizer_predicate_pushdown' THEN 'per row'
                         ELSE s || ' off' END, n, cp135_bag(q)
    FROM cp135_shape;
    EXECUTE format('RESET plexaridb.%s', s);
  END LOOP;
END $F$;
SELECT cp135_run('unbuilt');
SELECT public.test_store_build() IS NOT NULL AS cp135_built;
SELECT cp135_run('built');

-- every shape, each way, against the same shape evaluated per row
SELECT c.store, c.setting, count(*) AS shapes,
       count(*) FILTER (WHERE c.got = r.got) AS as_per_row
FROM cp135 c JOIN cp135 r ON r.store = c.store AND r.n = c.n AND r.setting = 'per row'
WHERE c.setting <> 'per row'
GROUP BY 1, 2 ORDER BY 1, 2;
-- Any that differ (none).
SELECT c.store, c.setting, s.shape, c.got, r.got AS per_row
FROM cp135 c JOIN cp135 r ON r.store = c.store AND r.n = c.n AND r.setting = 'per row'
JOIN cp135_shape s ON s.n = c.n
WHERE c.setting <> 'per row' AND c.got IS DISTINCT FROM r.got
ORDER BY 1, 2, c.n;
-- The expected answers, evaluated per row, on both stores.
SELECT count(*) AS pinned, count(*) FILTER (WHERE c.got = s.pinned) AS as_pinned
FROM cp135 c JOIN cp135_shape s ON s.n = c.n
WHERE s.pinned IS NOT NULL AND c.setting = 'per row';
SELECT c.store, s.shape, c.got, s.pinned FROM cp135 c JOIN cp135_shape s ON s.n = c.n
WHERE s.pinned IS NOT NULL AND c.setting = 'per row' AND c.got IS DISTINCT FROM s.pinned
ORDER BY 1, c.n;
-- No shape errors.
SELECT count(*) AS errors FROM cp135 WHERE got LIKE 'error:%';

-- Cleanup (scoped)
DROP FUNCTION cp135_run(text);
DROP FUNCTION cp135_bag(text);
DELETE FROM pdb_edges WHERE edge_type IN ('CP135L', 'CP135K', 'CP135F');
DELETE FROM pdb_nodes WHERE node_type IN ('CP135P', 'CP135C');
SELECT public.test_store_build() IS NOT NULL AS cp135_cleanup_rebuild;

-- ============================================================================
-- Every fast path has an off switch: each fast path's shape runs at the
-- defaults, with its own switch off, with every one of them off, and with
-- the count store's paths off (they come first, so the top-N degree
-- count answers only when they are off or decline).  The answers must not move.  Graph: a K330 cycle
-- 1->2->3->4->5->1 with a chord 2->4, and seventy W330 sources each
-- pointing at one of two A330 anchors (the anchored rewrite needs at
-- least 64 starting nodes).
-- ============================================================================
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('CREATE (n1:V330 {i: 1}), (n2:V330 {i: 2}), (n3:V330 {i: 3}), (n4:V330 {i: 4}), (n5:V330 {i: 5}),
 (n1)-[:K330]->(n2), (n2)-[:K330]->(n3), (n3)-[:K330]->(n4), (n4)-[:K330]->(n5), (n2)-[:K330]->(n4), (n5)-[:K330]->(n1),
 (:A330 {i: 100}), (:A330 {i: 101})') r;
SELECT count(*) FROM pdb_cypher('UNWIND range(1, 70) AS k MATCH (x:A330 {i: 100 + k % 2}) CREATE (:W330 {i: k})-[:L330]->(x)') r;
RESET client_min_messages;
SELECT public.test_store_build() IS NOT NULL AS v330_built;

CREATE FUNCTION v330_bag(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a text;
BEGIN
  SELECT coalesce(string_agg(r::text, ',' ORDER BY r::text), 'none') INTO a FROM pdb_cypher(q) r;
  RETURN a;
EXCEPTION WHEN others THEN
  RETURN 'error: ' || split_part(SQLERRM, ' at line', 1);
END $$;

-- counter: the fast path's own hit counter, where it has one
CREATE TEMP TABLE v330_form (sw text, q text, counter text);
INSERT INTO v330_form VALUES
 ('count_scan_sql', 'MATCH (n:V330) WHERE n.i > 1 RETURN count(*) AS r', NULL),
 ('dst_grouped_pushdown', 'MATCH (a:V330)-[:K330]->(b)-[:K330]->(c) RETURN c.i AS g, count(*) AS r', NULL),
 ('topn_degree_pushdown', 'MATCH (a:V330)-[:K330]->(b) WITH a, count(*) AS r ORDER BY r DESC LIMIT 2 RETURN r', NULL),
 ('topn_degree_pushdown', 'MATCH (a:A330)<-[:L330]-(b) WITH a, count(b) AS r ORDER BY r DESC LIMIT 1 RETURN r', NULL),
 ('gai_hub_aggregate', 'MATCH (h:V330 {i: 1})-[:K330]->(f:V330)-[:K330]->(t:V330) RETURN f.i AS g, count(DISTINCT t) AS r', 'pdb_gai_hub_hits'),
 ('aggregate_tree_pushdown', 'MATCH (s:V330 {i: 1})-[:K330]->(f:V330), (f)-[:K330]->(t:V330) RETURN t.i AS g, count(*) AS r', NULL),
 ('scan_expand_fusion', 'MATCH (a:V330)-[:K330]->(b) RETURN a.i * 10 + b.i AS r', NULL),
 ('anchored_expand_sql', 'UNWIND range(1, 70) AS k MATCH (w:W330 {i: k}) WITH w MATCH (w)-[:L330]->(x:A330) WHERE x.i = 101 RETURN count(w) AS r, sum(w.i) AS s', 'pdb_anchored_hop_hits'),
 ('expand_gai', 'UNWIND [2, 4] AS k MATCH (a:V330 {i: k}) WITH a MATCH (a)-[:K330]->(b) RETURN b.i AS r', 'pdb_gai_stats_hits'),
 ('shortest_csr', 'MATCH p = shortestPath((a:V330 {i: 1})-[:K330*..4]-(b:V330 {i: 4})) RETURN length(p) AS r', 'pdb_shortest_csr_hits'),
 ('shortest_csr', 'MATCH p = allShortestPaths((a:V330 {i: 1})-[:K330*..4]->(b:V330 {i: 5})) RETURN count(p) AS r', 'pdb_shortest_csr_hits'),
 ('shortest_csr', 'MATCH p = allShortestPaths((a:V330 {i: 1})-[:K330*..4]-(b:V330 {i: 4})) RETURN count(p) AS r', 'pdb_shortest_csr_hits'),
 ('shortest_csr', 'MATCH p = allShortestPaths((a:V330 {i: 1})-[:K330*1..4]-(b)) WHERE a <> b RETURN b.i AS g, count(p) AS r', 'pdb_shortest_csr_hits'),
 ('shortest_csr', 'MATCH p = ALL SHORTEST (a:V330 {i: 1})-[:K330]-{1,4}(b) RETURN b.i AS g, count(p) AS r', 'pdb_shortest_csr_hits'),
 ('varexpand_store_neighbors', 'MATCH (a:V330 {i: 1})-[:K330*1..3]->(b) RETURN b.i AS r', NULL),
 ('subq_pair_probe', 'MATCH (a:V330 {i: 2}), (b:V330) WHERE EXISTS { (a)-[:K330]-(b) } RETURN b.i AS r', 'pdb_subq_csr_probe_hits');

CREATE TEMP TABLE v330_run (way text, sw text, q text, answer text);
INSERT INTO v330_run SELECT 'defaults', sw, q, v330_bag(q) FROM v330_form;
DO $$
DECLARE s text;
BEGIN
  FOR s IN SELECT DISTINCT sw FROM v330_form LOOP
    PERFORM set_config('plexaridb.' || s, 'off', false);
    INSERT INTO v330_run SELECT s || ' off', f.sw, f.q, v330_bag(f.q) FROM v330_form f;
    PERFORM set_config('plexaridb.' || s, 'on', false);
  END LOOP;
  FOR s IN SELECT DISTINCT sw FROM v330_form LOOP
    PERFORM set_config('plexaridb.' || s, 'off', false);
  END LOOP;
  INSERT INTO v330_run SELECT 'all off', f.sw, f.q, v330_bag(f.q) FROM v330_form f;
  FOR s IN SELECT DISTINCT sw FROM v330_form LOOP
    PERFORM set_config('plexaridb.' || s, 'on', false);
  END LOOP;
  PERFORM set_config('plexaridb.count_store_paths', 'off', false);
  INSERT INTO v330_run SELECT 'count_store_paths off', f.sw, f.q, v330_bag(f.q) FROM v330_form f;
  PERFORM set_config('plexaridb.topn_degree_pushdown', 'off', false);
  INSERT INTO v330_run SELECT 'count_store_paths and topn off', f.sw, f.q, v330_bag(f.q) FROM v330_form f;
  PERFORM set_config('plexaridb.topn_degree_pushdown', 'on', false);
  PERFORM set_config('plexaridb.count_store_paths', 'on', false);
END $$;

-- The answers at the defaults (counted by hand from the graph above),
-- then every way that differs from them: none.
SELECT sw, q, answer FROM v330_run WHERE way = 'defaults' ORDER BY sw COLLATE "C", q COLLATE "C";
SELECT r.way, r.sw, r.q, r.answer, d.answer AS at_defaults
FROM v330_run r JOIN v330_run d ON d.way = 'defaults' AND d.q = r.q
WHERE r.way <> 'defaults' AND r.answer IS DISTINCT FROM d.answer ORDER BY r.way, r.q;
SELECT count(DISTINCT way) AS v330_ways FROM v330_run;

-- Each switch reaches its fast path: the fast path's counter moves at the
-- defaults and stays still with that switch off.  The hub walk declines
-- every chain it is offered here, so its counter stays still both ways.
CREATE FUNCTION v330_moves(q text, counter text) RETURNS bool LANGUAGE plpgsql AS $$
DECLARE b bigint; a bigint;
BEGIN
  EXECUTE format('SELECT %I()', counter) INTO b;
  PERFORM v330_bag(q);
  EXECUTE format('SELECT %I()', counter) INTO a;
  RETURN a > b;
END $$;
CREATE TEMP TABLE v330_reach (sw text, q text, at_defaults bool, switch_off bool);
DO $$
DECLARE f record; d bool; o bool;
BEGIN
  FOR f IN SELECT * FROM v330_form WHERE counter IS NOT NULL LOOP
    d := v330_moves(f.q, f.counter);
    PERFORM set_config('plexaridb.' || f.sw, 'off', false);
    o := v330_moves(f.q, f.counter);
    PERFORM set_config('plexaridb.' || f.sw, 'on', false);
    INSERT INTO v330_reach VALUES (f.sw, f.q, d, o);
  END LOOP;
END $$;
SELECT sw, at_defaults, switch_off, count(*) AS forms FROM v330_reach GROUP BY 1, 2, 3 ORDER BY 1, 2, 3;

DROP TABLE v330_form, v330_run, v330_reach;
DROP FUNCTION v330_moves(text, text);
DROP FUNCTION v330_bag(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:V330 OR n:W330 OR n:A330 DETACH DELETE n') r;
RESET client_min_messages;

-- ============================================================
-- A Filter over a hop's destination, rendered into a count's SQL, reads
-- the destination through the alias that SQL joins.  With literal
-- normalization and the index filter pushdown off, the predicate stays a
-- Filter above the hop, and the one-hop count (count_match_pushdown, in
-- every mode below) and the chained count (count_store_paths, on the whole
-- graph only: it declines under row security and the departure marker)
-- render it into statements that join the destination as dst.  The
-- grouped shapes check the same predicate on the paths that serve them.
-- Each answer is compared with the same count written in plain SQL over
-- the tables: on the whole graph, under a row security policy hiding a
-- node, and after a node leaves the default graph by a raw UPDATE of its
-- bit.
-- ============================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9630001, 'W630A', ARRAY['W630A'], '{"k": 1}'),
    (9630002, 'W630B', ARRAY['W630B'], '{"k": 2}'),
    (9630003, 'W630B', ARRAY['W630B'], '{"k": 3}'),
    (9630004, 'W630A', ARRAY['W630A'], '{"k": 4}'),
    (9630005, 'W630B', ARRAY['W630B'], '{"k": 5}'),
    (9630006, 'W630B', ARRAY['W630B'], '{"k": 6}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9630011, 9630001, 9630002, 'W630R'), (9630012, 9630001, 9630003, 'W630R'),
    (9630013, 9630003, 9630002, 'W630R'), (9630014, 9630003, 9630005, 'W630R'),
    (9630015, 9630004, 9630002, 'W630R'), (9630016, 9630002, 9630005, 'W630R'),
    (9630017, 9630003, 9630006, 'W630R'), (9630018, 9630004, 9630006, 'W630R'),
    (9630019, 9630001, 9630006, 'W630R'), (9630020, 9630001, 9630005, 'W630R'),
    (9630021, 9630001, 9630002, 'W630S'), (9630022, 9630004, 9630003, 'W630S'),
    (9630023, 9630001, 9630003, 'W630S');
SELECT public.test_store_build() IS NOT NULL AS w630_built;

-- The Cypher answer with the predicate left as a Filter, and the same
-- count in SQL.  Under row security the SQL reads the tables through the
-- same policies, so it counts what the session can see.
CREATE FUNCTION public.w630_cypher(p_q text) RETURNS text
LANGUAGE sql
SET plexaridb.cypher_lit_normalize = off
SET plexaridb.optimizer_index_filter_pushdown = off
AS $f$
    SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '')
      FROM plexaridb.pdb_cypher(p_q) r
$f$;
CREATE FUNCTION public.w630_hops() RETURNS TABLE (
    edge_id bigint, from_node bigint, to_node bigint, edge_type text, to_k int)
LANGUAGE sql AS $f$
    SELECT e.edge_id, e.from_node, e.to_node, e.edge_type,
           (b.properties->>'k')::int
      FROM plexaridb.pdb_edges e
      JOIN plexaridb.pdb_nodes a ON a.node_id = e.from_node AND a.in_default
      JOIN plexaridb.pdb_nodes b ON b.node_id = e.to_node AND b.in_default
     WHERE e.edge_type IN ('W630R', 'W630S')
$f$;
CREATE FUNCTION public.w630_probes(OUT shape text, OUT cypher text, OUT reference text)
RETURNS SETOF record LANGUAGE sql AS $f$
    SELECT 'one hop', public.w630_cypher(
        'MATCH (a)-[:W630R]->(b:W630B) WHERE b.k > 2 RETURN count(*) AS v'),
        (SELECT format('{"v": %s}', count(*)) FROM public.w630_hops() h
          WHERE h.edge_type = 'W630R' AND h.to_k > 2)
    UNION ALL
    SELECT 'one hop, anchored', public.w630_cypher(
        'MATCH (a:W630A)-[:W630R]->(b) WHERE b.k > 2 RETURN count(*) AS v'),
        (SELECT format('{"v": %s}', count(*)) FROM public.w630_hops() h
           JOIN plexaridb.pdb_nodes a ON a.node_id = h.from_node
          WHERE h.edge_type = 'W630R' AND h.to_k > 2 AND a.node_type = 'W630A')
    UNION ALL
    SELECT 'chained', public.w630_cypher(
        'MATCH (x:W630A)-[:W630S]->(a)-[:W630R]->(b:W630B) WHERE b.k > 2 RETURN count(*) AS v'),
        (SELECT format('{"v": %s}', count(*)) FROM public.w630_hops() s
           JOIN public.w630_hops() r ON r.from_node = s.to_node
           JOIN plexaridb.pdb_nodes x ON x.node_id = s.from_node
          WHERE s.edge_type = 'W630S' AND r.edge_type = 'W630R'
            AND x.node_type = 'W630A' AND r.to_k > 2)
    UNION ALL
    SELECT 'chained, distinct end', public.w630_cypher(
        'MATCH (x:W630A)-[:W630S]->(a)-[:W630R]->(b) WHERE b.k > 2 RETURN count(DISTINCT b) AS v'),
        (SELECT format('{"v": %s}', count(DISTINCT r.to_node)) FROM public.w630_hops() s
           JOIN public.w630_hops() r ON r.from_node = s.to_node
           JOIN plexaridb.pdb_nodes x ON x.node_id = s.from_node
          WHERE s.edge_type = 'W630S' AND r.edge_type = 'W630R'
            AND x.node_type = 'W630A' AND r.to_k > 2)
    UNION ALL
    SELECT 'grouped by source', public.w630_cypher(
        'MATCH (a:W630A)-[:W630R]->(b) WHERE b.k > 2 RETURN id(a) AS a, count(*) AS v'),
        (SELECT coalesce(string_agg(t, ' ' ORDER BY t), '') FROM (
            SELECT format('{"a": %s, "v": %s}', h.from_node, count(*)) AS t
              FROM public.w630_hops() h
              JOIN plexaridb.pdb_nodes a ON a.node_id = h.from_node
             WHERE h.edge_type = 'W630R' AND h.to_k > 2 AND a.node_type = 'W630A'
             GROUP BY h.from_node) g)
    UNION ALL
    SELECT 'top degree', public.w630_cypher(
        'MATCH (a:W630A)-[:W630R]->(b) WHERE b.k > 2 RETURN id(a) AS a, count(*) AS v ORDER BY v DESC LIMIT 1'),
        (SELECT format('{"a": %s, "v": %s}', h.from_node, count(*))
           FROM public.w630_hops() h
           JOIN plexaridb.pdb_nodes a ON a.node_id = h.from_node
          WHERE h.edge_type = 'W630R' AND h.to_k > 2 AND a.node_type = 'W630A'
          GROUP BY h.from_node ORDER BY count(*) DESC LIMIT 1)
$f$;

SELECT shape, cypher, cypher = reference AS agrees FROM public.w630_probes();

SET client_min_messages TO warning;
DROP ROLE IF EXISTS pdb_test_w630;
RESET client_min_messages;
CREATE ROLE pdb_test_w630;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w630;
GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO pdb_test_w630;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_w630;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY w630_all ON pdb_nodes USING (true);
CREATE POLICY w630_hide ON pdb_nodes AS RESTRICTIVE USING (node_id <> 9630005);
SET ROLE pdb_test_w630;
SELECT shape, cypher, cypher = reference AS agrees FROM public.w630_probes();
RESET ROLE;
DROP POLICY w630_all ON pdb_nodes;
DROP POLICY w630_hide ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
REVOKE ALL ON ALL TABLES IN SCHEMA plexaridb FROM pdb_test_w630;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA plexaridb FROM pdb_test_w630;
REVOKE ALL ON SCHEMA plexaridb FROM pdb_test_w630;
DROP ROLE pdb_test_w630;

UPDATE pdb_nodes SET in_default = false WHERE node_id = 9630003;
SELECT count(*) AS w630_marker FROM pdb_default_graph_partial;
SELECT shape, cypher, cypher = reference AS agrees FROM public.w630_probes();

DROP FUNCTION public.w630_probes();
DROP FUNCTION public.w630_hops();
DROP FUNCTION public.w630_cypher(text);
DELETE FROM pdb_edges WHERE edge_type IN ('W630R', 'W630S');
DELETE FROM pdb_nodes WHERE node_type IN ('W630A', 'W630B');

-- A grouped count whose column is named after the matched variable
-- (RETURN n.home AS home, count(*) AS n).  The output named n is the count
-- and home is the group key, whichever tier answers.  A tier that writes an
-- output into the slot of the variable its alias names puts the count where
-- a group key sits, and answers the count for both columns.  Each statement
-- runs with the store's counts on and off, and the rows must agree.
SELECT pdb_cypher('UNWIND [[1, ''h''], [2, ''g''], [3, ''g'']] AS p CREATE (:CpAlias {id: p[0], home: p[1]})') IS NOT NULL AS created;
CREATE FUNCTION pg_temp.cp_alias(q text, OUT rows_on jsonb, OUT same boolean)
LANGUAGE plpgsql AS $$
DECLARE
  off_rows jsonb;
BEGIN
  SET LOCAL plexaridb.count_store_paths = on;
  SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]') INTO rows_on FROM pdb_cypher(q) r;
  SET LOCAL plexaridb.count_store_paths = off;
  SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]') INTO off_rows FROM pdb_cypher(q) r;
  SET LOCAL plexaridb.count_store_paths = on;
  same := rows_on = off_rows;
END $$;
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:CpAlias) RETURN n.home AS home, count(*) AS n',
    'MATCH (n:CpAlias) RETURN count(*) AS n, n.home AS home',
    'MATCH (n:CpAlias {id: 2}) RETURN n.home AS home, count(*) AS n',
    'MATCH (n:CpAlias) RETURN n.home AS n, count(*) AS c',
    'MATCH (n:CpAlias) RETURN n.home AS home, count(*) AS n ORDER BY n DESC, home LIMIT 1',
    'MATCH (n:CpAlias) WITH n.home AS home, count(*) AS n RETURN home, n'
  ]) AS q, LATERAL pg_temp.cp_alias(q) AS r;
DELETE FROM pdb_nodes WHERE node_type = 'CpAlias';
