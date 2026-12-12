-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- Delta overflow refuses rather than returning incomplete adjacency
-- ==============================================================================
-- The delta holds plexaridb.delta_capacity entries (1,000,000 by default;
-- the test servers start with 250,000 so this fill stays short) and
-- each edge stages TWO entries (bidirectional), so capacity / 2 edges
-- committed in one transaction overflow the buffer.  Past the ceiling,
-- publishing the transaction's changes marks the store stale and drops the
-- changes that do not fit from the shared delta (the journal keeps them).
--
-- A traversal that merged the base with the surviving delta would return a
-- plausible wrong answer (a breadth-first search reaching fewer nodes than
-- the tables hold), silently.  The stale flag alone protects no read: only
-- the janitor and the WAL-apply worker read it, to decide when to rebuild.
--
-- So the neighbour accessors refuse, not their callers:
--   - The Cypher executor uses a CSR (compressed sparse row) fast path only
--     while the delta is empty, and a full buffer is never empty, so Cypher
--     takes the SQL path and stays correct while the buffer is dropped
--     (asserted below).
--   - pdb_graph_store_bfs answers from a breadth-first search in SQL
--     whenever the store's base does not answer for the caller's snapshot,
--     a dropped buffer included, so it stays correct too (asserted below).
--   - The CSR functions with no SQL path refuse with an error: their only
--     other choice is a wrong answer, and a bound the engine cannot honour
--     is refused, never truncated.
--
-- The rule this file holds: a bound that drops input past it must not let
-- its consumers report the survivors as the total.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- The V82 labels and the 982xxx id block are this test's own.  The build
-- first empties the delta, so the dropped count below does not depend on
-- anything staged before it.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 982000000+g, 'V82Node', ARRAY['V82Node'], '{}'::jsonb
FROM generate_series(1, 60000) g;
-- A ring of its own for the edges past the first 60,000, so the counts the
-- cells below read of 982000001 and 982000007 do not depend on the capacity.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 982500000+g, 'V82Node', ARRAY['V82Node'], '{}'::jsonb
FROM generate_series(1, 20000) g;
SELECT public.test_store_build();
SET client_min_messages = notice;

-- The ceiling is the server's plexaridb.delta_capacity, read at its start
-- and reported by the store's health.  Its default is what a server that
-- sets nothing gets.
SELECT boot_val AS capacity_default FROM pg_settings
 WHERE name = 'plexaridb.delta_capacity';
SELECT current_setting('plexaridb.delta_capacity') AS capacity_setting,
       delta_capacity::text = current_setting('plexaridb.delta_capacity') AS reported_alike
  FROM pdb_graph_store_health();
-- Each edge stages two entries, so capacity / 2 + 10,000 edges drop 20,000
-- past the ceiling, whatever it is.  Committed in one transaction; the staged
-- entries publish to the shared delta at PRE_COMMIT.
SELECT current_setting('plexaridb.delta_capacity')::int / 2 + 10000 AS v82_edges \gset
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 982000000+g, 982000000+g, 982000000+((g%60000)+1), 'V82Knows'
FROM generate_series(1, 60000) g
UNION ALL
SELECT 984000000+g, 982500000+(g%20000)+1, 982500000+((g+1)%20000)+1, 'V82Knows'
FROM generate_series(1, :v82_edges - 60000) g;

SELECT stale, dropped_count FROM pdb_graph_store_health();

-- ------------------------------------------------------------------------------
-- Cypher stays correct while the buffer is dropped: it sees a non-empty
-- delta and takes the SQL path.  Node 982000001 has exactly one outgoing
-- V82Knows edge.
-- ------------------------------------------------------------------------------
SELECT count(*) AS cypher_correct_during_window
FROM pdb_cypher('MATCH (a)-[:V82Knows]->(b) WHERE id(a) = 982000001 RETURN b') r;

-- ------------------------------------------------------------------------------
-- The store's BFS answers from SQL: the node and every neighbor, either
-- direction, as the edges table counts them.
-- ------------------------------------------------------------------------------
SELECT array_length(pdb_graph_store_bfs(982000001, 1), 1)
     = (SELECT 1 + count(DISTINCT n) FROM (
            SELECT to_node AS n FROM pdb_edges WHERE from_node = 982000001
            UNION SELECT from_node FROM pdb_edges WHERE to_node = 982000001) x
         WHERE n <> 982000001) AS bfs_answers_from_sql;
-- The CSR functions share the refusal: pdb_csr_topk, which answers for
-- any number of nodes written since the build, still refuses a dropped
-- buffer (csr_primitive_gate), whatever key it is asked for.
SELECT count(*) FROM pdb_csr_topk(ARRAY[982000001]::bigint[], 'V82Knows', 1, 'k', 1, true);

-- ------------------------------------------------------------------------------
-- (This runs after the refusal above, so the dropped count the refusal
-- names and the Cypher count come from this file's rows alone.)  With the
-- buffer stale, readers take the delta from the journal, and every row's
-- view key asks which journal segment is active.  That answer is cached: a
-- 5,000-row transaction in this state lists the store directory a handful
-- of times, never once per row.
-- ------------------------------------------------------------------------------
SELECT pdb_journal_dir_scans() AS scans_before \gset
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 982100000+g, 982000000+g, 982000000+((g%60000)+1), 'V82Knows'
FROM generate_series(1, 5000) g;
SELECT pdb_journal_dir_scans() - :scans_before <= 8 AS journal_probe_not_per_row;

-- ------------------------------------------------------------------------------
-- In this state the delta index outlives the transaction and, when only
-- the journal's tail moved, takes in the entries since its tail: N
-- transactions cost at most one index build.  Were it rebuilt from the
-- whole journal at every transaction's first probe -- one collect and sort
-- of every committed entry since the base -- a bulk load through the access
-- method would be quadratic.
-- ------------------------------------------------------------------------------
SELECT pdb_delta_index_builds() AS builds_before,
       pdb_delta_index_extends() AS extends_before \gset
SELECT format('INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) '
              'SELECT 982200000 + %s * 1000 + g, 982000000 + g, 982000000 + ((g %% 60000) + 1), ''V82Knows'' '
              'FROM generate_series(1, 100) g', n)
FROM generate_series(1, 10) n \gexec
SELECT pdb_delta_index_builds() - :builds_before <= 1 AS one_build_for_ten_transactions,
       pdb_delta_index_extends() - :extends_before >= 9 AS the_rest_extended;
-- the extended index is the delta: every row of the ten transactions is
-- visible, and a duplicate of one of them is refused
SELECT count(*) AS rows_after_ten_transactions FROM pdb_edges WHERE edge_id BETWEEN 982201000 AND 982210100;
SELECT count(*) AS visible_through_cypher
FROM pdb_cypher('MATCH (a)-[:V82Knows]->(b) WHERE id(a) = 982000007 RETURN b') r;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (982203007, 982000007, 982000008, 'V82Knows');
-- A writer in progress does not stop the index extending, and each view
-- judges that writer's entries against its own snapshot.  A prepared transaction is a writer that stays in progress,
-- and its commit moves no journal tail: an index that passed over its entries
-- would miss the edge from then on.  Written to the topology table: the
-- pdb_edges view buffers in a temporary table, which PREPARE refuses.
BEGIN;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (982300001, 982000011, 982000012, pdb_edge_type_id('V82Knows'));
PREPARE TRANSACTION 'v82_live_committed';
BEGIN;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (982300002, 982000011, 982000012, pdb_edge_type_id('V82Knows'));
PREPARE TRANSACTION 'v82_live_rolled_back';
SELECT count(*) AS prepared_edges_not_read FROM pdb_edges WHERE edge_id BETWEEN 982300001 AND 982300002;
SELECT pdb_delta_index_builds() AS builds_live \gset
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (982300003, 982000011, 982000012, 'V82Knows');
SELECT count(*) AS only_the_committed_edge FROM pdb_edges WHERE edge_id BETWEEN 982300001 AND 982300003;
SELECT pdb_delta_index_builds() = :builds_live AS extended_past_a_writer_in_progress;
COMMIT PREPARED 'v82_live_committed';
ROLLBACK PREPARED 'v82_live_rolled_back';
SELECT array_agg(edge_id ORDER BY edge_id) AS the_commit_is_read_and_the_rollback_is_not
FROM pdb_edges WHERE edge_id BETWEEN 982300001 AND 982300003;
SELECT count(*) AS read_through_cypher
FROM pdb_cypher('MATCH (a)-[r:V82Knows]->(b) WHERE id(a) = 982000011 AND id(r) >= 982300001 RETURN r') r;
SELECT pdb_delta_index_builds() = :builds_live AS no_build_for_either_verdict;
-- a node's rows through the access method after the extensions: node 7's
-- outgoing edges are its original one, the 5,000-row batch's and the ten
-- 100-row batches'
SELECT count(*) AS node_7_out FROM pdb_edges WHERE from_node = 982000007;

-- A rebuild clears the dropped state and the same call then succeeds.
SET client_min_messages = warning;
SELECT public.test_store_build() AS rebuilt;
SET client_min_messages = notice;
SELECT array_length(pdb_graph_store_bfs(982000001, 1), 1) >= 2
       AS traversal_works_after_rebuild;

-- A key lookup past a dropped buffer answers.  It reads the delta through the
-- view, which holds every entry from the journal, so it has no reason to
-- refuse; a refusal would stop every Cypher read that starts from a keyed
-- node until a rebuild finished.  The neighbour read skips its fast path and
-- takes the SQL path.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 983000000+g, 'V82Keyed', ARRAY['V82Keyed'], jsonb_build_object('k', g)
FROM generate_series(1, 100) g;
SELECT count(*) AS index_declared
FROM pdb_cypher('CREATE INDEX v82_keyed_k FOR (n:V82Keyed) ON (n.k)') r;
SELECT public.test_store_build() IS NOT NULL AS rebuilt_with_the_key;
SET client_min_messages = notice;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 983000000+g, 983000007, 982000000+((g%60000)+1), 'V82Keyed_R'
FROM generate_series(1, :v82_edges) g;
SELECT stale, dropped_count > 0 AS dropped FROM pdb_graph_store_health();
SELECT count(*) AS found_by_its_key
FROM pdb_cypher('MATCH (a:V82Keyed {k: 7}) RETURN id(a) AS id') r;
SELECT r AS neighbours_past_the_overflow
FROM pdb_cypher('MATCH (a:V82Keyed {k: 7})-[:V82Keyed_R]->(b) RETURN count(b) AS c') r;
SELECT count(*) AS by_sql FROM pdb_edges WHERE from_node = 983000007 AND edge_type = 'V82Keyed_R';
-- The CSR function with no SQL path refuses in this state too, as shown
-- above; a rebuild clears it.
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS rebuilt_again;
SET client_min_messages = notice;
SELECT r AS neighbours_after_the_rebuild
FROM pdb_cypher('MATCH (a:V82Keyed {k: 7})-[:V82Keyed_R]->(b) RETURN count(b) AS c') r;

-- ------------------------------------------------------------------------------
-- A buffer overflowed by node writes alone: the delta view, reading the
-- journal, holds no relationship entry, so the relationships are the base's.
-- A scan of them answers in full and by owner, and ANALYZE samples them.
-- They are not refused: the refusal is for readers that merge the buffer
-- itself, and refusing here would fail every count over them and every
-- ANALYZE until a rebuild.
-- ------------------------------------------------------------------------------
SELECT count(*) AS v82_knows FROM pdb_edges WHERE edge_type = 'V82Knows' \gset
SELECT count(*) AS v82_owned FROM pdb_edges_topology WHERE from_node = 983000007 \gset
-- A node write is one entry: capacity + 20,000 of them over the 80,000 V82Node
-- rows (whole passes, then the rest of one) drop 20,000, as above.
SELECT (current_setting('plexaridb.delta_capacity')::int + 20000) / 80000 AS v82_passes,
       (current_setting('plexaridb.delta_capacity')::int + 20000) % 80000 AS v82_rest \gset
SET client_min_messages = warning;
SELECT format('UPDATE pdb_nodes SET properties = jsonb_build_object(''w'', %s) '
              'WHERE node_type = ''V82Node''', n)
FROM generate_series(1, :v82_passes) n \gexec
SELECT format('UPDATE pdb_nodes SET properties = jsonb_build_object(''w'', 0) '
              'WHERE node_type = ''V82Node'' AND node_id IN (SELECT node_id FROM pdb_nodes '
              'WHERE node_type = ''V82Node'' ORDER BY node_id LIMIT %s)', :v82_rest)
WHERE :v82_rest > 0 \gexec
SET client_min_messages = notice;
SELECT stale, dropped_count > 0 AS dropped FROM pdb_graph_store_health();
SET enable_indexscan = off;
SET enable_bitmapscan = off;
SELECT count(*) = :v82_knows AS scan_past_a_node_overflow
FROM pdb_edges WHERE edge_type = 'V82Knows';
RESET enable_indexscan;
RESET enable_bitmapscan;
SET enable_seqscan = off;
SELECT count(*) = :v82_owned AS by_owner_past_a_node_overflow
FROM pdb_edges_topology WHERE from_node = 983000007;
RESET enable_seqscan;
ANALYZE pdb_edges_topology;
SELECT 'analyzed' AS analyze_past_a_node_overflow;
-- The CSR function with no SQL path still refuses.
SELECT count(*) FROM pdb_csr_topk(ARRAY[982000001]::bigint[], 'V82Knows', 1, 'k', 1, true);

-- Cleanup: scoped to this test's own label and id block.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V82Knows', 'V82Keyed_R');
DELETE FROM pdb_nodes WHERE node_type IN ('V82Node', 'V82Keyed');
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V82%';
SET client_min_messages = notice;

-- Rebuild so the store does not keep the overflowed delta.  The result is
-- not checked: only that the call returns.
SELECT public.test_store_build() IS NOT NULL AS csr_rebuild_attempted;
