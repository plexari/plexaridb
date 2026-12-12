-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: count store (pdb_label_counts, pdb_edge_type_counts, pdb_triple_counts)
-- Verifies trigger-maintained counts and the rebuild function.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ---------------------------------------------------------------------------
-- The count-store tables exist and hold none of THIS test's data yet.
-- Scoped to CS% so the check is order-independent — other tests in the
-- schedule legitimately populate these shared tables with their own labels.
-- ---------------------------------------------------------------------------
SELECT 'pdb_label_counts'      AS tbl, count(*) FROM pdb_label_counts      WHERE label LIKE 'CS%'
UNION ALL SELECT 'pdb_edge_type_counts', count(*) FROM pdb_edge_type_counts WHERE edge_type LIKE 'CS%'
UNION ALL SELECT 'pdb_triple_counts',    count(*) FROM pdb_triple_counts    WHERE rel_type LIKE 'CS%';

-- ---------------------------------------------------------------------------
-- INSERT path: nodes and edges populate counts via trigger
-- ---------------------------------------------------------------------------
SELECT pdb_create_node(900001, 'CSPerson', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(900002, 'CSPerson', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(900003, 'CSCity',   '{"name": "NYC"}'::jsonb);
SELECT pdb_create_edge(900001, 900002, 'CSKNOWS',    '{}'::jsonb);
SELECT pdb_create_edge(900001, 900003, 'CSLIVES_IN', '{}'::jsonb);
SELECT pdb_create_edge(900002, 900003, 'CSLIVES_IN', '{}'::jsonb);

SELECT label, count FROM pdb_label_counts
    WHERE label LIKE 'CS%' ORDER BY label;
SELECT edge_type, count FROM pdb_edge_type_counts
    WHERE edge_type LIKE 'CS%' ORDER BY edge_type;
SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
    WHERE rel_type LIKE 'CS%' ORDER BY src_label, rel_type, dst_label;

-- ---------------------------------------------------------------------------
-- DELETE path: removing edges and nodes decrements counts; zero rows pruned
--
-- ...EXCEPT for pdb_edge_type_counts rows carrying a type_id.  That column is
-- the type's stable identity in the graph store, and pruning it at count 0
-- frees the id for the next new type -- two relationships then share a number
-- and the graph store silently names the wrong one.  So an edge-type row with
-- an id survives to zero count, showing count 0, while label and triple
-- counts still prune.  See plexaridb_edge_type_registry for the invariant.
-- ---------------------------------------------------------------------------
DELETE FROM pdb_edges WHERE edge_type = 'CSKNOWS';
SELECT edge_type, count FROM pdb_edge_type_counts
    WHERE edge_type LIKE 'CS%' ORDER BY edge_type;
SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
    WHERE rel_type = 'CSKNOWS';

DELETE FROM pdb_edges WHERE edge_type = 'CSLIVES_IN';
DELETE FROM pdb_nodes WHERE node_id IN (900001, 900002, 900003);
SELECT count(*) AS remaining_cs_labels FROM pdb_label_counts WHERE label LIKE 'CS%';

-- Two CS edge-type rows survive at count 0, holding their stable type_ids.
-- Label counts still prune to zero above: only edge types carry an identity
-- that outlives their last edge.
SELECT count(*) AS remaining_cs_etypes FROM pdb_edge_type_counts WHERE edge_type LIKE 'CS%';

-- This test owns those rows, so it removes them -- leaving them would hand the
-- next test two type_ids it did not create.
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'CS%';
SELECT count(*) AS remaining_cs_triples FROM pdb_triple_counts WHERE rel_type LIKE 'CS%';

-- ---------------------------------------------------------------------------
-- skip_count_store bypass GUC: trigger short-circuits, then rebuild fixes
-- ---------------------------------------------------------------------------
SET plexaridb.skip_count_store = on;
SELECT pdb_create_node(900010, 'CSBypass', '{}'::jsonb);
SELECT pdb_create_node(900011, 'CSBypass', '{}'::jsonb);
SELECT pdb_create_edge(900010, 900011, 'CSBYPASS_REL', '{}'::jsonb);
RESET plexaridb.skip_count_store;

-- After bypass, counts are stale (zero for the skipped inserts)
SELECT count(*) FROM pdb_label_counts WHERE label = 'CSBypass';

-- Rebuild restores the truth.
--
-- pdb_count_store_rebuild() reports rows rebuilt GLOBALLY, so its row
-- counts depend on every label in the database, not just this test's.
-- Pinning them would make this test's output depend on the other tests.
-- The assertion that matters is that the rebuild covers each scope and
-- makes this test's own label correct again — checked here by scope
-- presence, and on the next line by CSBypass's restored count.
SELECT scope, rows > 0 AS rebuilt_some
FROM pdb_count_store_rebuild() ORDER BY scope;

SELECT label, count FROM pdb_label_counts WHERE label = 'CSBypass';
SELECT edge_type, count FROM pdb_edge_type_counts WHERE edge_type = 'CSBYPASS_REL';
SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
    WHERE rel_type = 'CSBYPASS_REL';

-- ---------------------------------------------------------------------------
-- One write per transaction: each statement stages its deltas, and the
-- transaction writes the net deltas once, when it commits.  Until then the
-- table shows committed counts, and pdb_label_counts_staged() the
-- transaction's own.  ROLLBACK TO drops a subtransaction's share, ROLLBACK
-- drops all of it, and a rebuild inside the transaction counts its rows once.
-- ---------------------------------------------------------------------------
BEGIN;
SELECT pdb_create_node(900020, 'CSTxn', '{}'::jsonb);
SELECT pdb_create_node(900021, 'CSTxn', '{}'::jsonb);
SELECT count(*) AS cstxn_rows_before_commit FROM pdb_label_counts WHERE label = 'CSTxn';
SELECT label, delta FROM pdb_label_counts_staged() WHERE label = 'CSTxn';
SAVEPOINT cs_txn;
SELECT pdb_create_node(900022, 'CSTxn', '{}'::jsonb);
SELECT label, delta FROM pdb_label_counts_staged() WHERE label = 'CSTxn';
ROLLBACK TO SAVEPOINT cs_txn;
SELECT label, delta FROM pdb_label_counts_staged() WHERE label = 'CSTxn';
-- the schema procedure lists a label this transaction created
SELECT pdb_cypher('CALL db.schema.visualization() YIELD nodes RETURN [n IN nodes WHERE n.name = ''CSTxn'' | n.name] AS names');
COMMIT;
SELECT label, count FROM pdb_label_counts WHERE label = 'CSTxn';
BEGIN;
SELECT pdb_create_node(900023, 'CSTxn', '{}'::jsonb);
ROLLBACK;
SELECT label, count FROM pdb_label_counts WHERE label = 'CSTxn';
BEGIN;
SELECT pdb_create_node(900024, 'CSTxn', '{}'::jsonb);
SELECT count(*) > 0 AS rebuilt FROM pdb_count_store_rebuild();
SELECT pdb_create_node(900025, 'CSTxn', '{}'::jsonb);
COMMIT;
SELECT label, count FROM pdb_label_counts WHERE label = 'CSTxn';
DELETE FROM pdb_nodes WHERE node_id BETWEEN 900020 AND 900029;
SELECT count(*) AS cstxn_after_delete FROM pdb_label_counts WHERE label = 'CSTxn';
-- a role that cannot write the table may not stage deltas
SET client_min_messages = warning;
DROP ROLE IF EXISTS cs_no_write;
RESET client_min_messages;
CREATE ROLE cs_no_write;
GRANT USAGE ON SCHEMA plexaridb TO cs_no_write;
SET ROLE cs_no_write;
SELECT _pdb_label_counts_stage(ARRAY['CSFake'], ARRAY[5]::bigint[]);
RESET ROLE;
REVOKE USAGE ON SCHEMA plexaridb FROM cs_no_write;
DROP ROLE cs_no_write;

-- ---------------------------------------------------------------------------
-- The counts describe the node_labels array alone, as a label scan reads
-- it: node_type is not a label.  A node whose array is empty is counted
-- under nothing, a multi-label node under each of its labels and not its
-- type, by the triggers and by the rebuild alike.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (900030, 'CSConvT', ARRAY['CSConvA', 'CSConvB'], '{}'::jsonb),
  (900031, 'CSConvT', ARRAY[]::text[],             '{}'::jsonb);
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'CSConv%' ORDER BY label;
SELECT count(*) AS csconv_rebuild_scopes FROM pdb_count_store_rebuild();
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'CSConv%' ORDER BY label;
SELECT * FROM _pdb_extract_node_labels(ARRAY['CSConvB', 'CSConvA', 'CSConvB']) ORDER BY 1;
DELETE FROM pdb_nodes WHERE node_id IN (900030, 900031);
SELECT count(*) AS csconv_after_delete FROM pdb_label_counts WHERE label LIKE 'CSConv%';

-- ---------------------------------------------------------------------------
-- A fresh store answers the rebuild from its own sections.  Once every
-- write is published (a build), the store carries no delta entry and this
-- transaction stages nothing, so the label-keyed section's entry counts,
-- the edge-type tally and one walk of the forward entries are the tables'
-- exact figures: the rebuild writes them without scanning a table.  The
-- figures are compared with the scans they replace over the whole
-- database, and read back for this section's data: a multi-label node is
-- counted under each label and keyed to the triples by its first, a node
-- with no label is in no triple and counted under nothing, a registered
-- type with no edge keeps its row at 0.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (900040, 'CSFresh',  ARRAY['CSFresh'],              '{}'::jsonb),
  (900041, 'CSFresh',  ARRAY['CSFresh'],              '{}'::jsonb),
  (900042, 'CSFreshT', ARRAY['CSFreshA', 'CSFreshB'], '{}'::jsonb),
  (900043, 'CSFreshT', ARRAY[]::text[],               '{}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (900040, 900040, 900041, 'CSFRESH_REL'),
  (900041, 900041, 900042, 'CSFRESH_REL'),
  (900042, 900042, 900040, 'CSFRESH_REL'),
  (900043, 900040, 900043, 'CSFRESH_REL'),
  (900044, 900043, 900041, 'CSFRESH_REL'),
  (900045, 900040, 900041, 'CSFRESH_NONE');
DELETE FROM pdb_edges WHERE edge_id = 900045;
SELECT pdb_store_fresh_for_tallies() AS fresh_before_build;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
RESET client_min_messages;
SELECT pdb_store_fresh_for_tallies() AS fresh_after_build;
SELECT (regexp_match(pdb_graph_store_info(), 'staged_pending=(\d+)'))[1] AS staged_pending;
-- the store's figures against the scans they replace: both differences empty
SELECT count(*) AS label_tally_diff FROM (
  (SELECT label, count FROM pdb_store_label_counts() WHERE count > 0
   EXCEPT
   SELECT lbl, count(*) FROM pdb_nodes, LATERAL _pdb_extract_node_labels(node_labels) lbl GROUP BY lbl)
  UNION ALL
  (SELECT lbl, count(*) FROM pdb_nodes, LATERAL _pdb_extract_node_labels(node_labels) lbl GROUP BY lbl
   EXCEPT
   SELECT label, count FROM pdb_store_label_counts() WHERE count > 0)) d;
SELECT count(*) AS edge_type_tally_diff FROM (
  (SELECT edge_type, count FROM pdb_store_edge_type_counts() WHERE count > 0
   EXCEPT
   SELECT c.edge_type, count(*) FROM pdb_edges_topology t
     JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id GROUP BY c.edge_type)
  UNION ALL
  (SELECT c.edge_type, count(*) FROM pdb_edges_topology t
     JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id GROUP BY c.edge_type
   EXCEPT
   SELECT edge_type, count FROM pdb_store_edge_type_counts() WHERE count > 0)) d;
SELECT count(*) AS triple_tally_diff FROM (
  (SELECT src_label, rel_type, dst_label, count FROM pdb_store_triple_counts()
   EXCEPT
   SELECT src.node_labels[1], c.edge_type, dst.node_labels[1], count(*)
     FROM pdb_edges_topology e
     JOIN pdb_edge_type_counts c ON c.type_id = e.edge_type_id
     JOIN pdb_nodes src ON src.node_id = e.from_node
     JOIN pdb_nodes dst ON dst.node_id = e.to_node
    WHERE src.node_labels[1] IS NOT NULL AND dst.node_labels[1] IS NOT NULL
    GROUP BY 1, 2, 3)
  UNION ALL
  (SELECT src.node_labels[1], c.edge_type, dst.node_labels[1], count(*)
     FROM pdb_edges_topology e
     JOIN pdb_edge_type_counts c ON c.type_id = e.edge_type_id
     JOIN pdb_nodes src ON src.node_id = e.from_node
     JOIN pdb_nodes dst ON dst.node_id = e.to_node
    WHERE src.node_labels[1] IS NOT NULL AND dst.node_labels[1] IS NOT NULL
    GROUP BY 1, 2, 3
   EXCEPT
   SELECT src_label, rel_type, dst_label, count FROM pdb_store_triple_counts())) d;
-- the rebuild on the fresh store, read back
SELECT count(*) AS fresh_rebuild_scopes FROM pdb_count_store_rebuild();
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'CSFresh%' ORDER BY label;
SELECT edge_type, count FROM pdb_edge_type_counts WHERE edge_type LIKE 'CSFRESH%' ORDER BY edge_type;
SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
    WHERE rel_type LIKE 'CSFRESH%' ORDER BY src_label, rel_type, dst_label;
-- the largest ids are the store's to answer: the base's, and a write of
-- this transaction is seen before it commits and gone when it rolls back
SELECT pdb_store_max_node_id() = (SELECT max(node_id) FROM pdb_nodes) AS node_max_agrees,
       pdb_store_max_edge_id() = (SELECT max(edge_id) FROM pdb_edges_topology) AS edge_max_agrees;
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT max(node_id) + 1000, 'CSFresh', ARRAY['CSFresh'] FROM pdb_nodes;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT max(edge_id) + 1000, 900040, 900041, 'CSFRESH_REL' FROM pdb_edges_topology;
SELECT pdb_store_fresh_for_tallies() AS fresh_with_staged_writes;
SELECT (regexp_match(pdb_graph_store_info(), 'staged_pending=(\d+)'))[1]::int > 0 AS staged_pending_seen;
SELECT pdb_store_max_node_id() = (SELECT max(node_id) FROM pdb_nodes) AS node_max_sees_staged,
       pdb_store_max_edge_id() = (SELECT max(edge_id) FROM pdb_edges_topology) AS edge_max_sees_staged;
ROLLBACK;
SELECT pdb_store_fresh_for_tallies() AS fresh_after_rollback;
SELECT pdb_store_max_node_id() = (SELECT max(node_id) FROM pdb_nodes) AS node_max_after_rollback,
       pdb_store_max_edge_id() = (SELECT max(edge_id) FROM pdb_edges_topology) AS edge_max_after_rollback;
-- a committed write makes the store unfresh: the rebuild scans again and
-- lands on the same figures
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (900044, 'CSFresh', ARRAY['CSFresh']);
SELECT pdb_store_fresh_for_tallies() AS fresh_after_commit;
SELECT count(*) AS scan_rebuild_scopes FROM pdb_count_store_rebuild();
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'CSFresh%' ORDER BY label;
SELECT pdb_store_max_node_id() = (SELECT max(node_id) FROM pdb_nodes) AS node_max_sees_delta;
DELETE FROM pdb_edges WHERE edge_type LIKE 'CSFRESH%';
DELETE FROM pdb_nodes WHERE node_id BETWEEN 900040 AND 900049;
SELECT count(*) AS csfresh_after_delete FROM pdb_label_counts WHERE label LIKE 'CSFresh%';

-- ---------------------------------------------------------------------------
-- The uncompacted deltas stay bounded, softly.  A READ COMMITTED commit
-- that leaves 4096 or more rows pending folds them into the base when the
-- fold's lock is free; one that finds it held leaves them for the next
-- fold, and the janitor folds on its own schedule.  So this database, with
-- a janitor beside it, asserts the counts and what an explicit fold
-- leaves, not when a commit folded: test/tap/t/064_count_fold.pl holds the
-- commit-time fold exactly, with the janitor off (a REPEATABLE READ commit
-- never folds; a tenant writer without EXECUTE on the fold still folds).
-- The planner's estimate view reads the base plus at most 4096 deltas.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 910000 + g, 'CSFold', ARRAY['CSFold' || g] FROM generate_series(1, 4100) g;
SELECT count(*) AS csfold_labels, sum(count) AS csfold_nodes
    FROM pdb_label_counts WHERE label LIKE 'CSFold%';
-- The estimate view adds at most 4096 deltas to the base, so it reads every
-- label once a fold has taken them.
SELECT pdb_count_store_compact() >= 0 AS folded_the_wide_write;  -- always-true: the fold runs; how many rows it takes depends on the janitor
SELECT count(*) AS csfold_estimates FROM pdb_label_count_estimates WHERE label LIKE 'CSFold%';
BEGIN ISOLATION LEVEL REPEATABLE READ;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 910001 AND 914100;
COMMIT;
SELECT count(*) AS csfold_after_rr_delete FROM pdb_label_counts WHERE label LIKE 'CSFold%';
SET client_min_messages = warning;
DROP ROLE IF EXISTS cs421_writer;
RESET client_min_messages;
CREATE ROLE cs421_writer;
SELECT pdb_grant_tenant_access('cs421_writer') IS NOT NULL AS cs421_granted;
SELECT has_function_privilege('cs421_writer', 'pdb_count_store_compact()', 'EXECUTE')
    AS writer_may_call_the_fold;
SET ROLE cs421_writer;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (914200, 'CSFold', ARRAY['CSFold']);
RESET ROLE;
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'CSFold%' ORDER BY label;
DELETE FROM pdb_nodes WHERE node_id = 914200;
DROP OWNED BY cs421_writer;
DROP ROLE cs421_writer;
-- a fold that fails leaves its rows for the next one and never aborts the
-- writer's commit: a trigger refuses every write of the base for a while
CREATE FUNCTION cs421_refuse() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN RAISE EXCEPTION 'cs421: the base refuses writes'; END $$;
CREATE TRIGGER cs421_refuse BEFORE INSERT OR UPDATE OR DELETE ON pdb_label_count_base
    FOR EACH ROW EXECUTE FUNCTION cs421_refuse();
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 920000 + g, 'CSFold', ARRAY['CSFold' || g] FROM generate_series(1, 4100) g;
SELECT count(*) AS committed_despite_the_failed_fold FROM pdb_nodes
    WHERE node_id BETWEEN 920001 AND 924100;
SELECT count(*) >= 4100 AS failed_fold_left_its_deltas FROM pdb_label_count_deltas;
SELECT count(*) AS csfold_labels_while_refused FROM pdb_label_counts WHERE label LIKE 'CSFold%';
DROP TRIGGER cs421_refuse ON pdb_label_count_base;
DROP FUNCTION cs421_refuse();
DELETE FROM pdb_nodes WHERE node_id BETWEEN 920001 AND 924100;
-- An explicit fold takes every committed row; no writer of this database
-- runs beside it, so none is left, within the bound.
SELECT pdb_count_store_compact() >= 0 AS folded_after_the_refusal;  -- always-true: the fold runs; how many rows it takes depends on the janitor
SELECT count(*) AS deltas_after_the_next_fold FROM pdb_label_count_deltas;
SELECT count(*) < 4096 AS deltas_within_the_bound FROM pdb_label_count_deltas;
SELECT count(*) AS csfold_labels_after FROM pdb_label_counts WHERE label LIKE 'CSFold%';

-- ---------------------------------------------------------------------------
-- Edge counts: every writer inserts deltas and none updates a shared row, at
-- READ COMMITTED as at the other levels; the writer's own rows are read
-- before it commits, where no fold can take them.  One statement writes
-- one triple delta per label pair, so 4100 pairs are the threshold's worth
-- at once; an explicit fold then takes them into the shared row.  When a
-- commit folds them is test/tap/t/064_count_fold.pl's.
-- ---------------------------------------------------------------------------
SELECT pdb_count_store_compact() >= 0 AS folded_before_the_edges;  -- always-true: the fold runs; how many rows it takes depends on the janitor
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 930000 + g, 'CSEdge', ARRAY['CSEdge' || g] FROM generate_series(0, 4100) g;
SELECT pdb_count_store_compact() >= 0 AS folded_the_nodes;  -- always-true: the fold runs; how many rows it takes depends on the janitor
SELECT count AS type_count_before FROM pdb_edge_types WHERE edge_type = 'CSEDGE_REL';
BEGIN;
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (930000, 930001, 'CSEDGE_REL');
SELECT count(*) AS one_row_in_each_delta FROM (
    SELECT 1 FROM pdb_edge_type_count_deltas d JOIN pdb_edge_types t USING (type_id)
     WHERE t.edge_type = 'CSEDGE_REL'
    UNION ALL
    SELECT 1 FROM pdb_triple_count_deltas WHERE rel_type = 'CSEDGE_REL') u;
SELECT count AS shared_row_not_written FROM pdb_edge_types WHERE edge_type = 'CSEDGE_REL';
SELECT count AS counted_through_the_view FROM pdb_edge_type_counts WHERE edge_type = 'CSEDGE_REL';
COMMIT;
BEGIN ISOLATION LEVEL REPEATABLE READ;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 930000 + g, 930000, 'CSEDGE_REL' FROM generate_series(1, 4100) g;
COMMIT;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 930000, 930000 + g, 'CSEDGE_REL' FROM generate_series(1, 4100) g;
SELECT pdb_count_store_compact() >= 0 AS folded_the_edges;  -- always-true: the fold runs; how many rows it takes depends on the janitor
SELECT count(*) AS triple_deltas_after_edge_commit FROM pdb_triple_count_deltas
    WHERE rel_type = 'CSEDGE_REL';
SELECT count(*) AS type_deltas_after_edge_commit FROM pdb_edge_type_count_deltas d
    JOIN pdb_edge_types t USING (type_id) WHERE t.edge_type = 'CSEDGE_REL';
SELECT count AS folded_into_the_row FROM pdb_edge_types WHERE edge_type = 'CSEDGE_REL';
SELECT sum(count) AS triples_counted FROM pdb_triple_counts WHERE rel_type = 'CSEDGE_REL';
SELECT count(*) AS edges_written FROM pdb_edges WHERE edge_type = 'CSEDGE_REL';
DELETE FROM pdb_edges WHERE edge_type = 'CSEDGE_REL';
SELECT count AS none_left FROM pdb_edge_type_counts WHERE edge_type = 'CSEDGE_REL';
SELECT count(*) AS no_triples_left FROM pdb_triple_counts WHERE rel_type = 'CSEDGE_REL';
DELETE FROM pdb_nodes WHERE node_id BETWEEN 930000 AND 934100;

-- ---------------------------------------------------------------------------
-- One statement's triples, against a recount.  The nodes carry the
-- label arrays a statement meets: one label, two in either order, one
-- repeated, none at all (the table refuses a null label).  One INSERT of
-- edges over every ordered pair (some pairs twice), then one UPDATE moving
-- some to another type, then one DELETE of others.  After each, the counts
-- of the section's types equal a recount over the edges there are: an edge
-- counts once for each distinct source label, its type and each distinct
-- target label.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (946401, 'W459TA', ARRAY['W459TA'], '{}'),
    (946402, 'W459TA', ARRAY['W459TA', 'W459TB'], '{}'),
    (946403, 'W459TB', ARRAY['W459TB', 'W459TA'], '{}'),
    (946404, 'W459TA', ARRAY['W459TA', 'W459TA'], '{}'),
    (946405, 'W459TC', ARRAY['W459TC'], '{}'),
    (946406, 'W459TD', ARRAY[]::text[], '{}');
CREATE TEMP VIEW w459t3_recount AS
SELECT a.l AS src_label, t.edge_type AS rel_type, b.l AS dst_label, count(*)::bigint AS count
  FROM pdb_edges_topology e
  JOIN pdb_edge_types t ON t.type_id = e.edge_type_id
  JOIN pdb_nodes s ON s.node_id = e.from_node
  JOIN pdb_nodes d ON d.node_id = e.to_node,
       LATERAL (SELECT DISTINCT x FROM unnest(s.node_labels) x WHERE x IS NOT NULL) a(l),
       LATERAL (SELECT DISTINCT x FROM unnest(d.node_labels) x WHERE x IS NOT NULL) b(l)
 WHERE t.edge_type LIKE 'W459TR%'
 GROUP BY 1, 2, 3;
CREATE TEMP VIEW w459t3_differ AS
SELECT count(*) AS differ FROM (
    (SELECT * FROM w459t3_recount
     EXCEPT SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
             WHERE rel_type LIKE 'W459TR%')
    UNION ALL
    (SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
      WHERE rel_type LIKE 'W459TR%'
     EXCEPT SELECT * FROM w459t3_recount)) d;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
SELECT a, b, CASE WHEN (a + b) % 2 = 0 THEN 'W459TR1' ELSE 'W459TR2' END
  FROM generate_series(946401, 946406) a, generate_series(946401, 946406) b
UNION ALL
SELECT a, 946402, 'W459TR1' FROM generate_series(946401, 946406) a;
SELECT (SELECT differ FROM w459t3_differ) AS w459t3_differ_after_insert,
       (SELECT sum(count) FROM pdb_triple_counts WHERE rel_type LIKE 'W459TR%') AS w459t3_triples;
UPDATE pdb_edges SET edge_type = 'W459TR3'
 WHERE edge_type = 'W459TR1' AND from_node IN (946402, 946405);
SELECT (SELECT differ FROM w459t3_differ) AS w459t3_differ_after_update,
       (SELECT sum(count) FROM pdb_triple_counts WHERE rel_type = 'W459TR3') AS w459t3_moved;
DELETE FROM pdb_edges WHERE edge_type = 'W459TR2' AND to_node IN (946403, 946404);
SELECT (SELECT differ FROM w459t3_differ) AS w459t3_differ_after_delete,
       (SELECT sum(count) FROM pdb_triple_counts WHERE rel_type LIKE 'W459TR%') AS w459t3_triples;
SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
 WHERE rel_type LIKE 'W459TR%' ORDER BY 1, 2, 3;
-- Cleanup (scoped)
DROP VIEW w459t3_differ;
DROP VIEW w459t3_recount;
DELETE FROM pdb_edges WHERE edge_type LIKE 'W459TR%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'W459T%';
SELECT count(*) AS w459t3_none_left FROM pdb_triple_counts WHERE rel_type LIKE 'W459TR%';

-- ---------------------------------------------------------------------------
-- A transaction's statements each append their count deltas.  300
-- one-row relationship writes of one type in one transaction leave 300 rows
-- in each delta table under its xid and update none: an update of the
-- transaction's own row walks every version its earlier statements left.
-- The counts read inside it are exact, a savepoint rolled back takes its
-- statements' share, and after COMMIT they equal a recount.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (946421, 'W459TS', ARRAY['W459TS'], '{}'),
    (946422, 'W459TT', ARRAY['W459TT'], '{}');
CREATE TEMP VIEW w459t4_state AS
SELECT (SELECT count(*) FROM pdb_edge_type_count_deltas d JOIN pdb_edge_types t USING (type_id)
         WHERE t.edge_type = 'W459TR4' AND d.xid = pg_current_xact_id()) AS type_rows,
       (SELECT count(*) FROM pdb_triple_count_deltas
         WHERE rel_type = 'W459TR4' AND xid = pg_current_xact_id()) AS triple_rows,
       (SELECT sum(n_tup_upd) FROM pg_stat_xact_user_tables
         WHERE schemaname = 'plexaridb'
           AND relname IN ('pdb_edge_type_count_deltas', 'pdb_triple_count_deltas')) AS updated,
       (SELECT count FROM pdb_edge_type_counts WHERE edge_type = 'W459TR4') AS type_count,
       (SELECT count FROM pdb_triple_counts WHERE rel_type = 'W459TR4') AS triple_count;
BEGIN;
DO $$
BEGIN
    FOR i IN 1..300 LOOP
        INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (946421, 946422, 'W459TR4');
    END LOOP;
END $$;
SELECT 'after 300 statements' AS w459t4, * FROM w459t4_state;
SAVEPOINT w459t4;
DO $$
BEGIN
    FOR i IN 1..50 LOOP
        INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (946421, 946422, 'W459TR4');
    END LOOP;
END $$;
SELECT 'in the savepoint' AS w459t4, type_rows, triple_rows, type_count, triple_count FROM w459t4_state;
ROLLBACK TO SAVEPOINT w459t4;
SELECT 'rolled back to it' AS w459t4, type_rows, triple_rows, type_count, triple_count FROM w459t4_state;
COMMIT;
SELECT (SELECT count FROM pdb_edge_type_counts WHERE edge_type = 'W459TR4') AS w459t4_type_count,
       (SELECT count FROM pdb_triple_counts
         WHERE src_label = 'W459TS' AND rel_type = 'W459TR4' AND dst_label = 'W459TT') AS w459t4_triple_count,
       (SELECT count(*) FROM pdb_edges WHERE edge_type = 'W459TR4') AS w459t4_recount;
-- Cleanup (scoped)
DROP VIEW w459t4_state;
DELETE FROM pdb_edges WHERE edge_type = 'W459TR4';
DELETE FROM pdb_nodes WHERE node_type LIKE 'W459T%';
SELECT (SELECT count FROM pdb_edge_type_counts WHERE edge_type = 'W459TR4') AS w459t4_type_none_left,
       (SELECT count(*) FROM pdb_triple_counts WHERE rel_type = 'W459TR4') AS w459t4_triples_none_left;

-- ---------------------------------------------------------------------------
-- The label-count triggers group a statement's rows by their label arrays
-- and expand each array's distinct labels once.  One statement of mixed
-- arrays (two labels, a repeated label, one label), one UPDATE that keeps,
-- drops and adds labels and leaves some rows as they were, and deletes:
-- after each the counts agree with a recount from the nodes (no rows), and
-- a transaction's staged deltas are the grouped sums.
-- ---------------------------------------------------------------------------
CREATE TEMP VIEW w459lc_diff AS
WITH want AS (SELECT x.l AS label, count(*) AS n
                FROM pdb_nodes n,
                     LATERAL (SELECT DISTINCT u FROM unnest(n.node_labels) u
                               WHERE u IS NOT NULL) x(l)
               WHERE n.node_id BETWEEN 946501 AND 946599
               GROUP BY x.l),
     have AS (SELECT label, count AS n FROM pdb_label_counts WHERE label LIKE 'W459L%')
SELECT coalesce(w.label, h.label) AS label, w.n AS recount, h.n AS counted
  FROM want w FULL JOIN have h USING (label)
 WHERE w.n IS DISTINCT FROM h.n;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT 946500 + g, 'W459LA', '{}'::jsonb,
       CASE g % 4 WHEN 0 THEN ARRAY['W459LA']
                  WHEN 1 THEN ARRAY['W459LA', 'W459LB']
                  WHEN 2 THEN ARRAY['W459LB', 'W459LA', 'W459LB']
                  ELSE ARRAY['W459LC'] END
  FROM generate_series(1, 40) g;
SELECT 'inserted' AS w459lc, label, count FROM pdb_label_counts
 WHERE label LIKE 'W459L%' ORDER BY label;
SELECT 'inserted' AS w459lc, * FROM w459lc_diff;
UPDATE pdb_nodes
   SET node_labels = CASE node_id % 3 WHEN 0 THEN ARRAY['W459LA']
                                      WHEN 1 THEN ARRAY['W459LD', 'W459LA', 'W459LD']
                                      ELSE node_labels END
 WHERE node_id BETWEEN 946501 AND 946540;
SELECT 'relabelled' AS w459lc, label, count FROM pdb_label_counts
 WHERE label LIKE 'W459L%' ORDER BY label;
SELECT 'relabelled' AS w459lc, * FROM w459lc_diff;
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT 946540 + g, 'W459LA', '{}'::jsonb,
       CASE WHEN g <= 6 THEN ARRAY['W459LB', 'W459LE'] ELSE ARRAY['W459LE'] END
  FROM generate_series(1, 10) g;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 946501 AND 946504;
SELECT 'staged' AS w459lc, label, delta FROM pdb_label_counts_staged()
 WHERE label LIKE 'W459L%' ORDER BY label;
ROLLBACK;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 946501 AND 946520;
SELECT 'half deleted' AS w459lc, * FROM w459lc_diff;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 946501 AND 946599;
SELECT 'deleted' AS w459lc, count(*) AS labels_left FROM pdb_label_counts
 WHERE label LIKE 'W459L%';
DROP VIEW w459lc_diff;

-- ---------------------------------------------------------------------------
-- The node table's UPDATE triggers that answer a property write -- the label
-- counts, the node epoch and the property epoch -- are C, reading the
-- transition tables themselves.  Their SQL bodies are kept here as oracles
-- that record what they would have done: each statement below runs in a
-- transaction of its own, and its staged label deltas, whether it marked
-- the node epoch (a writer row at commit) and whether it moved the property
-- epoch (by one, however many rows) must be the oracles' answers.  The
-- shapes: labels reordered, traded, set to themselves, repeated, with
-- another lower bound or two dimensions (a NULL label the access method
-- refuses); properties
-- NULL, an array, {"k": null} against no k, 7.0 against 7 inside a nested
-- value; types moved into, out of and between registered types; a row a
-- BEFORE trigger skips; a key registered by the same statement; zero rows;
-- 3,000 rows of which a third change labels.
-- ---------------------------------------------------------------------------
-- Whether a committed transaction marked the node epoch: its writer row is
-- there, or a store build whose snapshot saw it has stamped since, and may
-- have deleted the row as no longer needed.  Then the mark cannot be read
-- back, and the answer is NULL rather than a guess.  The stamp test is the
-- one pdb_store_node_epoch makes.
CREATE FUNCTION pg_temp.node_writer_mark(p_xid xid8) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN p_xid IS NULL THEN false
        WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_store_node_writers WHERE writer = p_xid) THEN true
        WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_store_node_stamp s
                      WHERE s.built_snapshot IS NOT NULL
                        AND pg_visible_in_snapshot(p_xid, s.built_snapshot)) THEN NULL
        ELSE false END
$$;
-- The writer rows committed since p_from (an xid taken before the writes),
-- or NULL once a build has stamped a snapshot whose xmin is past p_from: a
-- build deletes the writer rows below that xmin, so the count cannot be
-- read back.
CREATE FUNCTION pg_temp.writer_rows_since(p_from xid8) RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN EXISTS (SELECT 1 FROM plexaridb.pdb_store_node_stamp s
                      WHERE s.built_snapshot IS NOT NULL
                        AND pg_snapshot_xmin(s.built_snapshot) > p_from) THEN NULL
        ELSE (SELECT count(*) FROM plexaridb.pdb_store_node_writers WHERE writer >= p_from) END
$$;
CREATE TEMP TABLE w459u_want_labels (stmt int, label text, delta bigint);
CREATE TEMP TABLE w459u_want_node (stmt int, marks boolean);
CREATE TEMP TABLE w459u_want_prop (stmt int);
CREATE TEMP TABLE w459u_got (stmt int, labels_agree boolean, node_marked boolean,
                             node_oracle boolean, prop_moved bigint, prop_oracle boolean);
CREATE FUNCTION pg_temp.w459u_old_labels() RETURNS trigger LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp AS $$
BEGIN
    INSERT INTO w459u_want_labels
    SELECT current_setting('w459u.stmt')::int, x.lbl, x.c
    FROM (
        SELECT a.lbl, sum(g.n)::bigint AS c
          FROM (SELECT node_labels, -COUNT(*) AS n FROM old_rows GROUP BY node_labels
                UNION ALL
                SELECT node_labels, COUNT(*) AS n FROM new_rows GROUP BY node_labels) g,
               LATERAL (SELECT DISTINCT u FROM pg_catalog.unnest(g.node_labels) u
                         WHERE u IS NOT NULL) a(lbl)
         GROUP BY a.lbl
    ) x
    WHERE x.c <> 0;
    RETURN NULL;
END $$;
CREATE FUNCTION pg_temp.w459u_old_node() RETURNS trigger LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp SET enable_nestloop = off AS $$
BEGIN
    INSERT INTO w459u_want_node
    SELECT current_setting('w459u.stmt')::int,
           EXISTS (SELECT 1 FROM old_rows o
                   LEFT JOIN new_rows n ON n.node_id = o.node_id
                   WHERE n.node_id IS NULL
                      OR n.node_type IS DISTINCT FROM o.node_type
                      OR n.node_labels IS DISTINCT FROM o.node_labels);
    RETURN NULL;
END $$;
CREATE FUNCTION pg_temp.w459u_old_prop() RETURNS trigger LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_store_hot_properties h
                WHERE h.node_type = NEW.node_type
                  AND (OLD.properties -> h.prop_key)
                      IS DISTINCT FROM (NEW.properties -> h.prop_key))
       OR EXISTS (SELECT 1 FROM pdb_store_node_columns h
                   WHERE h.node_type = NEW.node_type
                     AND (OLD.properties -> h.prop_key)
                         IS DISTINCT FROM (NEW.properties -> h.prop_key))
       OR (OLD.node_type IS DISTINCT FROM NEW.node_type
           AND (EXISTS (SELECT 1 FROM pdb_store_hot_properties h
                         WHERE h.node_type IN (OLD.node_type, NEW.node_type))
                OR EXISTS (SELECT 1 FROM pdb_store_node_columns h
                            WHERE h.node_type IN (OLD.node_type, NEW.node_type))))
    THEN
        INSERT INTO w459u_want_prop VALUES (current_setting('w459u.stmt')::int);
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER w459u_old_labels AFTER UPDATE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.w459u_old_labels();
CREATE TRIGGER w459u_old_node AFTER UPDATE ON pdb_nodes
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.w459u_old_node();
CREATE TRIGGER w459u_old_prop AFTER UPDATE ON pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION pg_temp.w459u_old_prop();
-- One statement in its own transaction, against the oracles.
CREATE PROCEDURE pg_temp.w459u_run(p_n int, p_stmt text) LANGUAGE plpgsql AS $$
DECLARE
    x xid8; p0 bigint; p1 bigint; agree boolean;
BEGIN
    SELECT epoch INTO p0 FROM plexaridb.pdb_store_prop_epoch;
    PERFORM set_config('w459u.stmt', p_n::text, false);
    EXECUTE p_stmt;
    SELECT NOT EXISTS (
        SELECT 1 FROM (SELECT label, delta FROM plexaridb.pdb_label_counts_staged()
                        WHERE label LIKE 'W459U%') g
        FULL JOIN (SELECT label, sum(delta) AS delta FROM w459u_want_labels
                    WHERE stmt = p_n GROUP BY label) w USING (label)
        WHERE g.delta IS DISTINCT FROM w.delta) INTO agree;
    x := pg_current_xact_id_if_assigned();
    COMMIT;
    SELECT epoch INTO p1 FROM plexaridb.pdb_store_prop_epoch;
    INSERT INTO w459u_got
    VALUES (p_n, agree, pg_temp.node_writer_mark(x),
            coalesce((SELECT bool_or(marks) FROM w459u_want_node WHERE stmt = p_n), false),
            p1 - p0, EXISTS (SELECT 1 FROM w459u_want_prop WHERE stmt = p_n));
    COMMIT;
END $$;
INSERT INTO pdb_store_hot_properties (prop_key, node_type) VALUES ('k', 'W459UR');
INSERT INTO pdb_store_node_columns (node_type, prop_key) VALUES ('W459UR', 'h');
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels) VALUES
    (946701, 'W459UR', '{"k": 7, "x": 1}', ARRAY['W459UA']),
    (946702, 'W459UR', '{"k": 7.0, "h": "s"}', ARRAY['W459UA', 'W459UB']),
    (946703, 'W459UU', '{"k": 1}', ARRAY['W459UB']),
    (946704, 'W459UR', '{"k": 2}', ARRAY['W459UA', 'W459UC']),
    (946705, 'W459UR', '{"k": 3}', ARRAY['W459UC']),
    (946706, 'W459UR', '{"k": 4}', ARRAY['W459UA']),
    (946707, 'W459UR', '{"k": 5}', ARRAY[]::text[]),
    (946708, 'W459UR', NULL, ARRAY['W459UD']),
    (946709, 'W459UR', '{"j": [1, 2]}', ARRAY['W459UD']),
    (946710, 'W459UR', '{"k": null}', ARRAY['W459UD']),
    (946711, 'W459UR', '{"k": {"a": [1, 2]}}', ARRAY['W459UD']),
    (946712, 'W459UU', '{"k": 2}', ARRAY['W459UE']);
CALL pg_temp.w459u_run(1, $q$UPDATE plexaridb.pdb_nodes SET properties = properties || '{"x": 9}'
                             WHERE node_id IN (946701, 946702, 946703)$q$);
CALL pg_temp.w459u_run(2, $q$UPDATE plexaridb.pdb_nodes SET properties = jsonb_set(properties, '{k}', '8')
                             WHERE node_id IN (946701, 946702, 946706)$q$);
CALL pg_temp.w459u_run(3, $q$UPDATE plexaridb.pdb_nodes SET properties = '{"k": 8.0, "x": 9}'
                             WHERE node_id = 946701$q$);
CALL pg_temp.w459u_run(4, $q$UPDATE plexaridb.pdb_nodes SET node_labels = ARRAY['W459UB', 'W459UA']
                             WHERE node_id = 946702$q$);
CALL pg_temp.w459u_run(5, $q$UPDATE plexaridb.pdb_nodes SET node_labels = node_labels
                             WHERE node_id BETWEEN 946701 AND 946712$q$);
CALL pg_temp.w459u_run(6, $q$UPDATE plexaridb.pdb_nodes
                                SET node_labels = CASE node_id WHEN 946701 THEN ARRAY['W459UB']
                                                               ELSE ARRAY['W459UA'] END
                              WHERE node_id IN (946701, 946703)$q$);
CALL pg_temp.w459u_run(7, $q$UPDATE plexaridb.pdb_nodes SET node_labels = ARRAY['W459UC', 'W459UC']
                             WHERE node_id = 946707$q$);
CALL pg_temp.w459u_run(8, $q$UPDATE plexaridb.pdb_nodes SET node_labels = '[0:1]={W459UA,W459UC}'
                             WHERE node_id = 946704$q$);
CALL pg_temp.w459u_run(9, $q$UPDATE plexaridb.pdb_nodes SET node_labels = '{{W459UC,W459UA},{W459UF,W459UC}}'
                             WHERE node_id = 946705$q$);
CALL pg_temp.w459u_run(10, $q$UPDATE plexaridb.pdb_nodes SET node_type = 'W459UR'
                              WHERE node_id = 946712$q$);
CALL pg_temp.w459u_run(11, $q$UPDATE plexaridb.pdb_nodes SET node_type = 'W459UV'
                              WHERE node_id = 946703$q$);
CALL pg_temp.w459u_run(12, $q$UPDATE plexaridb.pdb_nodes SET node_type = 'W459UU'
                              WHERE node_id = 946712$q$);
CALL pg_temp.w459u_run(13, $q$UPDATE plexaridb.pdb_nodes SET properties = '{"k": 1}'
                              WHERE node_id = 946708$q$);
CALL pg_temp.w459u_run(14, $q$UPDATE plexaridb.pdb_nodes SET properties = '{}'
                              WHERE node_id = 946710$q$);
CALL pg_temp.w459u_run(15, $q$UPDATE plexaridb.pdb_nodes SET properties = '{"j": 3}'
                              WHERE node_id = 946709$q$);
CALL pg_temp.w459u_run(16, $q$UPDATE plexaridb.pdb_nodes SET properties = '{"k": {"a": [1, 2.0]}}'
                              WHERE node_id = 946711$q$);
CALL pg_temp.w459u_run(17, $q$UPDATE plexaridb.pdb_nodes SET properties = '{"k": {"a": [1, 3]}}'
                              WHERE node_id = 946711$q$);
CALL pg_temp.w459u_run(18, $q$UPDATE plexaridb.pdb_nodes SET properties = properties || '{"h": "t"}'
                              WHERE node_id = 946702$q$);
CALL pg_temp.w459u_run(19, $q$UPDATE plexaridb.pdb_nodes SET properties = properties || '{"h": "t"}'
                              WHERE node_id = 946703$q$);
CREATE FUNCTION pg_temp.w459u_skip() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RETURN NULL; END $$;
CREATE TRIGGER w459u_skip BEFORE UPDATE ON pdb_nodes FOR EACH ROW
    WHEN (OLD.node_id = 946702) EXECUTE FUNCTION pg_temp.w459u_skip();
CALL pg_temp.w459u_run(20, $q$UPDATE plexaridb.pdb_nodes
                                 SET node_labels = ARRAY['W459UF'], properties = '{"k": 99}'
                               WHERE node_id IN (946701, 946702)$q$);
DROP TRIGGER w459u_skip ON pdb_nodes;
CALL pg_temp.w459u_run(21, $q$WITH r AS (INSERT INTO plexaridb.pdb_store_hot_properties (prop_key, node_type)
                                         VALUES ('q', 'W459UV') RETURNING 1)
                             UPDATE plexaridb.pdb_nodes SET properties = properties || '{"q": 1}'
                              WHERE node_id = 946703$q$);
CALL pg_temp.w459u_run(22, $q$UPDATE plexaridb.pdb_nodes SET node_labels = ARRAY['W459UG']
                              WHERE false$q$);
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT 946800 + g, CASE WHEN g % 2 = 0 THEN 'W459UR' ELSE 'W459UU' END,
       jsonb_build_object('k', g % 5, 'h', 's'), ARRAY['W459US', 'W459UT']
  FROM generate_series(1, 3000) g;
CALL pg_temp.w459u_run(23, $q$UPDATE plexaridb.pdb_nodes
                                 SET node_labels = CASE WHEN node_id % 3 = 0 THEN ARRAY['W459US']
                                                        ELSE node_labels END,
                                     properties = properties || jsonb_build_object('x', node_id)
                               WHERE node_id BETWEEN 946801 AND 949800$q$);
CALL pg_temp.w459u_run(24, $q$UPDATE plexaridb.pdb_nodes
                                 SET properties = jsonb_set(properties, '{k}', to_jsonb(node_id % 7))
                               WHERE node_id BETWEEN 946801 AND 949800$q$);
SELECT stmt, labels_agree, coalesce(node_marked = node_oracle, true) AS node_mark_agrees,
       node_oracle, prop_moved, prop_oracle
  FROM w459u_got ORDER BY stmt;
-- Each statement as the oracles said: the labels agree, the node epoch was
-- marked when the oracle body would have, and the property epoch moved by
-- one exactly when the oracle row trigger would have fired for any row.
SELECT stmt FROM w459u_got
 WHERE NOT labels_agree OR node_marked IS DISTINCT FROM node_oracle AND node_marked IS NOT NULL
    OR prop_moved <> CASE WHEN prop_oracle THEN 1 ELSE 0 END
 ORDER BY stmt;
SELECT coalesce(w.label, h.label) AS label, w.n AS recount, h.n AS counted
  FROM (SELECT x.l AS label, count(*) AS n
          FROM pdb_nodes n,
               LATERAL (SELECT DISTINCT u FROM unnest(n.node_labels) u WHERE u IS NOT NULL) x(l)
         WHERE n.node_id BETWEEN 946701 AND 949800 GROUP BY x.l) w
  FULL JOIN (SELECT label, count AS n FROM pdb_label_counts WHERE label LIKE 'W459U%') h
    USING (label)
 WHERE w.n IS DISTINCT FROM h.n;
DROP TRIGGER w459u_old_labels ON pdb_nodes;
DROP TRIGGER w459u_old_node ON pdb_nodes;
DROP TRIGGER w459u_old_prop ON pdb_nodes;
-- A C trigger fired other than as an AFTER UPDATE statement trigger with
-- both transition tables refuses.
CREATE TEMP TABLE w459u_t (node_id bigint, node_type text, node_labels text[], properties jsonb);
INSERT INTO w459u_t VALUES (1, 'W459UR', ARRAY['W459UA'], '{}');
CREATE TRIGGER w459u_bad AFTER UPDATE ON w459u_t FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb._pdb_label_counts_maintain_upd();
UPDATE w459u_t SET properties = '{"k": 1}';
DROP TRIGGER w459u_bad ON w459u_t;
CREATE TRIGGER w459u_bad AFTER UPDATE ON w459u_t FOR EACH ROW
    EXECUTE FUNCTION plexaridb._pdb_store_node_epoch_bump_upd();
UPDATE w459u_t SET properties = '{"k": 1}';
DROP TRIGGER w459u_bad ON w459u_t;
CREATE TRIGGER w459u_bad AFTER INSERT ON w459u_t REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION plexaridb._pdb_store_prop_epoch_bump();
INSERT INTO w459u_t VALUES (2, 'W459UR', ARRAY['W459UA'], '{}');
DROP TABLE w459u_t;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 946701 AND 949800;
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W459UR', 'W459UV');
DELETE FROM pdb_store_node_columns WHERE node_type = 'W459UR';

-- ---------------------------------------------------------------------------
-- The node table's INSERT statement triggers read the new rows themselves.
-- Each statement runs in its own transaction; what it staged is compared
-- with a recount of the rows it inserted (per label, the rows whose array
-- holds it), and the node epoch is marked exactly when a row was inserted.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE w462i_got (stmt int, labels_agree boolean, staged int, node_marked boolean,
                             inserted boolean);
CREATE PROCEDURE pg_temp.w462i_run(p_n int, p_lo bigint, p_hi bigint, p_stmt text)
LANGUAGE plpgsql AS $$
DECLARE
    x xid8; agree boolean; n_staged int; n_rows bigint;
BEGIN
    EXECUTE p_stmt;
    SELECT count(*) INTO n_staged FROM plexaridb.pdb_label_counts_staged() WHERE label LIKE 'W462I%';
    SELECT NOT EXISTS (
        SELECT 1 FROM (SELECT label, delta FROM plexaridb.pdb_label_counts_staged()
                        WHERE label LIKE 'W462I%') g
        FULL JOIN (SELECT a.lbl AS label, sum(g.n)::bigint AS delta
                     FROM (SELECT node_labels, count(*) AS n FROM plexaridb.pdb_nodes
                            WHERE node_id BETWEEN p_lo AND p_hi GROUP BY node_labels) g,
                          LATERAL (SELECT DISTINCT u FROM unnest(g.node_labels) u
                                    WHERE u IS NOT NULL) a(lbl)
                    GROUP BY a.lbl) w USING (label)
        WHERE g.delta IS DISTINCT FROM w.delta) INTO agree;
    SELECT count(*) INTO n_rows FROM plexaridb.pdb_nodes WHERE node_id BETWEEN p_lo AND p_hi;
    x := pg_current_xact_id_if_assigned();
    COMMIT;
    INSERT INTO w462i_got VALUES (p_n, agree, n_staged, pg_temp.node_writer_mark(x), n_rows > 0);
    COMMIT;
END $$;
CALL pg_temp.w462i_run(1, 951001, 951001, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
    VALUES (951001, 'W462IR', ARRAY['W462IA'])$q$);
CALL pg_temp.w462i_run(2, 951002, 951005, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels) VALUES
    (951002, 'W462IR', ARRAY['W462IA', 'W462IB']),
    (951003, 'W462IR', ARRAY['W462IA', 'W462IB']),
    (951004, 'W462IR', ARRAY['W462IB', 'W462IA']),
    (951005, 'W462IR', ARRAY['W462IC'])$q$);
CALL pg_temp.w462i_run(3, 951006, 951006, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
    VALUES (951006, 'W462IR', ARRAY['W462ID', 'W462ID', 'W462IA', 'W462ID'])$q$);
CALL pg_temp.w462i_run(4, 951007, 951008, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels) VALUES
    (951007, 'W462IR', ARRAY['W462IE', 'W462IA', 'W462IE']),
    (951008, 'W462IR', ARRAY['W462IE'])$q$);
-- The table refuses a NULL label before any trigger sees it (and the column
-- is NOT NULL), so neither reaches the count.
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels) VALUES (951013, 'W462IR', ARRAY['W462IE', NULL]);
CALL pg_temp.w462i_run(5, 951009, 951010, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels) VALUES
    (951009, 'W462IR', ARRAY[]::text[]),
    (951010, 'W462IR', '[0:1]={W462IF,W462IA}')$q$);
CALL pg_temp.w462i_run(6, 951011, 951011, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
    VALUES (951011, 'W462IR', '{{W462IG,W462IA},{W462IH,W462IG}}')$q$);
CALL pg_temp.w462i_run(7, 951012, 951012, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
    SELECT 951012, 'W462IR', ARRAY['W462IZ'] WHERE false$q$);
CALL pg_temp.w462i_run(8, 951101, 954100, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
    SELECT 951100 + g, 'W462IR',
           CASE g % 3 WHEN 0 THEN ARRAY['W462IS', 'W462IT'] WHEN 1 THEN ARRAY['W462IT'] ELSE ARRAY['W462IU', 'W462IS', 'W462IU'] END
      FROM generate_series(1, 3000) g$q$);
-- Two statements in one transaction add up.
CALL pg_temp.w462i_run(9, 954201, 954202, $q$WITH a AS (INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
                                                         VALUES (954201, 'W462IR', ARRAY['W462IV']) RETURNING 1)
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels) VALUES (954202, 'W462IR', ARRAY['W462IV', 'W462IW'])$q$);
-- The counts switched off: nothing is staged, and the node set still changed.
SET plexaridb.skip_count_store = on;
CALL pg_temp.w462i_run(10, 954301, 954301, $q$INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
    VALUES (954301, 'W462IR', ARRAY['W462IX'])$q$);
RESET plexaridb.skip_count_store;
SELECT stmt, labels_agree, staged, coalesce(node_marked = inserted, true) AS node_mark_agrees,
       inserted
  FROM w462i_got ORDER BY stmt;
SELECT stmt FROM w462i_got
 WHERE (stmt <> 10 AND NOT labels_agree) OR node_marked IS DISTINCT FROM inserted AND node_marked IS NOT NULL
    OR (stmt = 10 AND staged <> 0)
 ORDER BY stmt;
-- The committed counts are the recount (the row inserted with the counts off aside).
SELECT coalesce(w.label, h.label) AS label, w.n AS recount, h.n AS counted
  FROM (SELECT x.l AS label, count(*) AS n
          FROM pdb_nodes n,
               LATERAL (SELECT DISTINCT u FROM unnest(n.node_labels) u WHERE u IS NOT NULL) x(l)
         WHERE n.node_id BETWEEN 951001 AND 954202 GROUP BY x.l) w
  FULL JOIN (SELECT label, count AS n FROM pdb_label_counts WHERE label LIKE 'W462I%') h
    USING (label)
 WHERE w.n IS DISTINCT FROM h.n;
-- Fired other than after an INSERT statement with the new rows, each refuses.
CREATE TEMP TABLE w462i_t (node_id bigint, node_type text, node_labels text[], properties jsonb);
CREATE TRIGGER w462i_bad AFTER INSERT ON w462i_t FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb._pdb_label_counts_maintain_ins();
INSERT INTO w462i_t VALUES (1, 'W462IR', ARRAY['W462IA'], '{}');
DROP TRIGGER w462i_bad ON w462i_t;
CREATE TRIGGER w462i_bad AFTER DELETE ON w462i_t REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION plexaridb._pdb_label_counts_maintain_ins();
DELETE FROM w462i_t;
DROP TRIGGER w462i_bad ON w462i_t;
CREATE TRIGGER w462i_bad AFTER INSERT ON w462i_t FOR EACH ROW
    EXECUTE FUNCTION plexaridb._pdb_store_node_epoch_bump_ins();
INSERT INTO w462i_t VALUES (1, 'W462IR', ARRAY['W462IA'], '{}');
DROP TABLE w462i_t;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 951001 AND 954301;

-- ---------------------------------------------------------------------------
-- The property-epoch trigger answers "is this key registered" from the
-- backend's copy of both registries.  A session that has already asked
-- hears every later change: its own at the next statement, one it rolled
-- back (a transaction, a savepoint) as if it never was, and either registry.
-- Each row: the statement, and how far the property epoch moved over it.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (949901, 'W462R', ARRAY['W462R'], '{"k": 0, "j": 0}');
CREATE TEMP TABLE w462r_got (step int, what text, moved bigint);
CREATE PROCEDURE pg_temp.w462r_step(p_step int, p_what text, p_stmt text) LANGUAGE plpgsql AS $$
DECLARE
    p0 bigint; p1 bigint;
BEGIN
    SELECT epoch INTO p0 FROM plexaridb.pdb_store_prop_epoch;
    EXECUTE p_stmt;
    SELECT epoch INTO p1 FROM plexaridb.pdb_store_prop_epoch;
    INSERT INTO w462r_got VALUES (p_step, p_what, p1 - p0);
END $$;
CALL pg_temp.w462r_step(1, 'nothing registered',
    $q$UPDATE plexaridb.pdb_nodes SET properties = jsonb_set(properties, '{k}', '1') WHERE node_id = 949901$q$);
INSERT INTO pdb_store_hot_properties (prop_key, node_type) VALUES ('k', 'W462R');
CALL pg_temp.w462r_step(2, 'hot property registered',
    $q$UPDATE plexaridb.pdb_nodes SET properties = jsonb_set(properties, '{k}', '2') WHERE node_id = 949901$q$);
CALL pg_temp.w462r_step(3, 'another key of the type',
    $q$UPDATE plexaridb.pdb_nodes SET properties = jsonb_set(properties, '{j}', '3') WHERE node_id = 949901$q$);
BEGIN;
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W462R';
SELECT epoch AS w462r_e0 FROM pdb_store_prop_epoch \gset
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{k}', '4') WHERE node_id = 949901;
SELECT epoch - :w462r_e0 AS moved_while_unregistered_in_this_transaction FROM pdb_store_prop_epoch;
ROLLBACK;
CALL pg_temp.w462r_step(5, 'the unregistering rolled back',
    $q$UPDATE plexaridb.pdb_nodes SET properties = jsonb_set(properties, '{k}', '5') WHERE node_id = 949901$q$);
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W462R';
CALL pg_temp.w462r_step(6, 'unregistered',
    $q$UPDATE plexaridb.pdb_nodes SET properties = jsonb_set(properties, '{k}', '6') WHERE node_id = 949901$q$);
BEGIN;
SAVEPOINT w462r;
INSERT INTO pdb_store_node_columns (node_type, prop_key) VALUES ('W462R', 'j');
SELECT epoch AS w462r_e0 FROM pdb_store_prop_epoch \gset
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{j}', '7') WHERE node_id = 949901;
SELECT epoch - :w462r_e0 AS moved_with_a_column_registered_under_a_savepoint FROM pdb_store_prop_epoch;
ROLLBACK TO w462r;
SELECT epoch AS w462r_e0 FROM pdb_store_prop_epoch \gset
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{j}', '8') WHERE node_id = 949901;
SELECT epoch - :w462r_e0 AS moved_after_the_savepoint_rolled_back FROM pdb_store_prop_epoch;
COMMIT;
INSERT INTO pdb_store_node_columns (node_type, prop_key) VALUES ('W462R', 'j');
CALL pg_temp.w462r_step(9, 'node column registered',
    $q$UPDATE plexaridb.pdb_nodes SET properties = jsonb_set(properties, '{j}', '9') WHERE node_id = 949901$q$);
UPDATE pdb_store_node_columns SET prop_key = 'k' WHERE node_type = 'W462R';
CALL pg_temp.w462r_step(10, 'the column renamed away from the key',
    $q$UPDATE plexaridb.pdb_nodes SET properties = jsonb_set(properties, '{j}', '10') WHERE node_id = 949901$q$);
SELECT * FROM w462r_got ORDER BY step;
-- The registries' triggers fire for a replication apply too.
SELECT c.relname, t.tgenabled
  FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
 WHERE t.tgname = 'zz_pdb_registry_changed' ORDER BY c.relname;
DELETE FROM pdb_nodes WHERE node_id = 949901;
DELETE FROM pdb_store_node_columns WHERE node_type = 'W462R';

-- ---------------------------------------------------------------------------
-- A node insert and its commit plan nothing once warm.  CREATE and a MERGE
-- that creates insert the node through one kept plan, and the commit writes
-- the label deltas and the writer row through kept plans.  planner_runs
-- counts every planning in the backend: after the warm-up, each of the six
-- writes below plans its own statement (a MERGE's key lookup is the
-- store's, on a label no node of the build carries, and plans nothing), and
-- the reading query plans itself: 6 + 1.  The rows they store keep the
-- labels as each caller built them (none is {''} for CREATE, {} for a
-- MERGE), quotes and commas in a label, and empty and nested
-- properties.
-- ---------------------------------------------------------------------------
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 1, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 2, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 3, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 4, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 5, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 6, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 7, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 8, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 9, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 10, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 11, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 12, w459k: 1})');
SELECT pg_current_xact_id() AS w459k_x0 \gset
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w459k_p0 \gset
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 101, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 102, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:W459K {k: 103, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 201, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 202, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459K {k: 203, w459k: 1})');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w459k_p0 AS w459k_plans;
SELECT coalesce(pg_temp.writer_rows_since(:'w459k_x0') = 6, true) AS w459k_six_writer_rows;
SELECT count AS w459k_label_count FROM pdb_label_counts WHERE label = 'W459K';
SELECT count(*) FROM pdb_cypher('CREATE ({k: 301, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:W459KA:W459KB {k: 302, w459k: 1})');
SELECT count(*) FROM pdb_cypher('CREATE (:`W459K''q,x` {k: 303, w459k: 1, nest: {a: [1, {b: "x''y"}]}})');
SELECT count(*) FROM pdb_cypher('MERGE (n {k: 304, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459KA:W459KB {k: 305, w459k: 1})');
SELECT count(*) FROM pdb_cypher('MERGE (n:`W459K''q,x` {k: 306, w459k: 1})');
SELECT (properties->>'k')::int AS k, node_type, node_labels, properties - 'k' - 'w459k' AS rest
  FROM pdb_nodes WHERE properties->>'w459k' = '1' AND (properties->>'k')::int > 300
 ORDER BY 1;
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W459K_%' OR label = '' ORDER BY 1;
DELETE FROM pdb_nodes WHERE properties->>'w459k' = '1';
-- A relationship insert plans nothing once warm either: one kept plan
-- without properties and one with them, and one for the type's id.  The
-- six writes below repeat two warmed texts with their values as
-- parameters.  Each plans itself and the scans for its two nodes (the key
-- is no indexed id, so each is two SQL statements holding the value), and
-- the reading query plans itself: 6 x 5 + 1.  The rows stored have no
-- payload for no properties and for {}, keep quotes and nested values,
-- and drop null values.
SELECT count(*) FROM pdb_cypher('CREATE (:W462E {k: 1}), (:W462E {k: 2})');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 0}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 0}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 0}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 0}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 0}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 0}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w462e_p0 \gset
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 1}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 2}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (a)-[:W462ER {n: $n}]->(b)',
                                     '{"a": 1, "b": 2, "n": 3}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (a:W462E {k: $a}), (b:W462E {k: $b}) CREATE (b)-[:W462ER]->(a)',
                                     '{"a": 1, "b": 2}');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w462e_p0 AS w462e_plans;
SELECT count(*) FROM pdb_cypher('MATCH (a:W462E {k: 1}), (b:W462E {k: 2}) CREATE (a)-[:W462ES {}]->(b)');
SELECT count(*) FROM pdb_cypher('MATCH (a:W462E {k: 1}), (b:W462E {k: 2}) CREATE (a)-[:W462ES {s: "x''y\"z", nest: {a: [1, {b: null}]}, gone: null}]->(b)');
SELECT count(*) FROM pdb_cypher('MATCH (a:W462E {k: 1}), (b:W462E {k: 2}) MERGE (b)-[:W462ES {m: 1}]->(a)');
SELECT count(*) FROM pdb_cypher('MATCH (a:W462E {k: 1}), (b:W462E {k: 2}) MERGE (a)-[:W462ET]->(b)');
SELECT edge_type, (a.properties->>'k')::int AS from_k, e.properties, count(*)
  FROM pdb_edges e JOIN pdb_nodes a ON a.node_id = e.from_node
 WHERE edge_type LIKE 'W462E_' GROUP BY 1, 2, 3 ORDER BY 1, 2, 3::text;
SELECT edge_type, count(*) AS payload_rows
  FROM pdb_edges_topology t JOIN pdb_edge_types ty ON ty.type_id = t.edge_type_id
  JOIN pdb_edge_payload p USING (edge_id)
 WHERE ty.edge_type LIKE 'W462E_' GROUP BY 1 ORDER BY 1;
SELECT count(*) FROM pdb_cypher('MATCH (n:W462E) DETACH DELETE n');

-- ---------------------------------------------------------------------------
-- A batched SET plans nothing once warm.  Outside every scope and over at
-- most ten ids, MATCH ... SET n.k = v, and the SET after a MERGE that finds
-- its node, update through a kept plan of their text with the ids, the key
-- and the value as parameters.  planner_runs counts every planning in the
-- backend: after the warm-up, the six writes below and the reading query
-- plan 13 times (a MERGE's key lookup is the store's, on a label no node of
-- the build carries, and plans nothing).  Eleven ids keep the literal
-- text, so the plan is made for their number: one planning more than ten
-- ids.  Two warm SETs of a relationship go through a kept plan too.
-- Under a scope (a label list here) the update keeps its literal text and
-- plans each time.  The values stored are exact: a string holding a
-- quote, an integer past 2^53, a float, a bool, a list, a nested map with
-- a null inside, a null (the key removed), a key holding a quote, a comma
-- and braces, a parameter, and a relationship's set and removed keys.
-- ---------------------------------------------------------------------------
SELECT count(*) FROM pdb_cypher('UNWIND range(1, 40) AS i CREATE (:W459S {k: i, gone: 1})');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 1}) SET n.v = 1');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 2}) SET n.v = 1');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 3}) SET n.v = 1');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459S {k: 4}) SET n.v = 1');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459S {k: 5}) SET n.v = 1');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459S {k: 6}) SET n.v = 1');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w459s_p0 \gset
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 7}) SET n.v = 2');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 8}) SET n.v = 2');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 9}) SET n.v = 2');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459S {k: 10}) SET n.v = 2');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459S {k: 11}) SET n.v = 2');
SELECT count(*) FROM pdb_cypher('MERGE (n:W459S {k: 12}) SET n.v = 2');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w459s_p0 AS w459s_plans;
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S) WHERE n.k <= 10 SET n.t = 1');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S) WHERE n.k <= 11 SET n.t = 1');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w459s_p1 \gset
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S) WHERE n.k <= 10 SET n.t = 2');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w459s_p1 AS w459s_plans_ten \gset
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w459s_p2 \gset
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S) WHERE n.k <= 11 SET n.t = 2');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w459s_p2 - :w459s_plans_ten
    AS w459s_eleven_plans_more;
SET plexaridb.allowed_labels = 'W459S';
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 22}) SET n.s = 1');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w459s_p4 \gset
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 23}) SET n.s = 1');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 24}) SET n.s = 1');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w459s_p4 AS w459s_scoped_plans;
RESET plexaridb.allowed_labels;
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 13}) SET n.v = "x''y"');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 14}) SET n.v = 9007199254740993');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 15}) SET n.v = 0.1');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 16}) SET n.v = true');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 17}) SET n.v = [1, "a", 2.5]');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 18}) SET n.v = {a: [1, {b: "x''y"}], c: null}');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 19}) SET n.gone = null');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S {k: 20}) SET n.`q''c,{x}` = 1');
SELECT count(*) FROM pdb_cypher_bolt('MATCH (n:W459S {k: $k}) SET n.v = $v',
                                     '{"k": 21, "v": "p\"q"}');
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S) WHERE n.k > 29 SET n.v = "wide"');
SELECT count(*) FROM pdb_cypher('MATCH (a:W459S {k: 1}), (b:W459S {k: 2}) CREATE (a)-[:W459SR {gone: 1}]->(b)');
SELECT count(*) FROM pdb_cypher('MATCH ()-[r:W459SR]->() SET r.v = 1');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w459s_p3 \gset
SELECT count(*) FROM pdb_cypher('MATCH ()-[r:W459SR]->() SET r.v = 2');
SELECT count(*) FROM pdb_cypher('MATCH ()-[r:W459SR]->() SET r.v = 3');
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w459s_p3 AS w459s_edge_plans;
SELECT count(*) FROM pdb_cypher('MATCH ()-[r:W459SR]->() SET r.v = "x''y"');
SELECT count(*) FROM pdb_cypher('MATCH ()-[r:W459SR]->() SET r.gone = null');
SELECT (properties->>'k')::int AS k, properties - 'k' AS rest
  FROM pdb_nodes WHERE node_type = 'W459S' ORDER BY 1;
SELECT properties FROM pdb_edges WHERE edge_type = 'W459SR';
SELECT count(*) FROM pdb_cypher('MATCH (n:W459S) DETACH DELETE n');

-- ---------------------------------------------------------------------------
-- The commit's count rows are put on their tables directly: a node write
-- leaves one row per label and the writer's row with no INSERT run, and
-- count_rows_direct counts them.  The rows are the ones the statement
-- wrote; a transaction of several writes nets to one row a label and one
-- writer's row; an aborted one leaves none.  When a table has more for
-- an INSERT to run (a trigger here), the commit runs the INSERT statement
-- instead, and its rows are the same; so does a session with a tenant
-- set.
-- ---------------------------------------------------------------------------
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint AS w462d_d0 \gset
SELECT pg_current_xact_id() AS w462d_x0 \gset
SELECT count(*) FROM pdb_cypher('CREATE (:W462DA:W462DB {k: 1})');
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint - :w462d_d0 AS w462d_direct_rows;
SELECT coalesce(pg_temp.writer_rows_since(:'w462d_x0') = 1, true) AS w462d_one_writer_row;
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W462D_' ORDER BY 1;
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint AS w462d_d1 \gset
BEGIN;
SELECT count(*) FROM pdb_cypher('CREATE (:W462DA {k: 2})');
SELECT count(*) FROM pdb_cypher('CREATE (:W462DA {k: 3})');
SELECT count(*) FROM pdb_cypher('MATCH (n:W462DA {k: 1}) DELETE n');
SELECT count(*) FROM pdb_cypher('CREATE (:W462DC {k: 4})');
SELECT pg_current_xact_id() AS w462d_tx \gset
COMMIT;
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint - :w462d_d1 AS w462d_txn_direct_rows;
SELECT coalesce(pg_temp.writer_rows_since(:'w462d_x0') = 2, true) AS w462d_two_writer_rows;
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W462D_' ORDER BY 1;
-- The transaction's own rows, one a label: all of them, or none once a fold
-- (this session's or the janitor's) has taken them into the base.
SELECT coalesce((SELECT string_agg(label || ' ' || n || ' ' || net, ', ' ORDER BY label)
                   FROM (SELECT label, count(*) AS n, sum(delta) AS net FROM pdb_label_count_deltas
                          WHERE label LIKE 'W462D_' AND xid = :'w462d_tx' GROUP BY 1) t)
                = 'W462DA 1 1, W462DB 1 -1, W462DC 1 1', true) AS w462d_one_row_a_label;
BEGIN;
SELECT count(*) FROM pdb_cypher('CREATE (:W462DA {k: 5})');
ROLLBACK;
SELECT coalesce(pg_temp.writer_rows_since(:'w462d_x0') = 2, true) AS w462d_still_two_writer_rows;
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W462D_' ORDER BY 1;
CREATE FUNCTION w462d_pass() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER w462d_served BEFORE INSERT ON pdb_label_count_deltas
    FOR EACH ROW EXECUTE FUNCTION w462d_pass();
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint AS w462d_d2 \gset
SELECT count(*) FROM pdb_cypher('CREATE (:W462DA:W462DB {k: 6})');
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint - :w462d_d2 AS w462d_served_direct_rows;
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W462D_' ORDER BY 1;
DROP TRIGGER w462d_served ON pdb_label_count_deltas;
CREATE TRIGGER w462d_served BEFORE INSERT ON pdb_store_node_writers
    FOR EACH ROW EXECUTE FUNCTION w462d_pass();
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint AS w462d_d3 \gset
SELECT count(*) FROM pdb_cypher('CREATE (:W462DA {k: 7})');
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint - :w462d_d3 AS w462d_served_direct_rows;
SELECT coalesce(pg_temp.writer_rows_since(:'w462d_x0') = 4, true) AS w462d_four_writer_rows;
DROP TRIGGER w462d_served ON pdb_store_node_writers;
DROP FUNCTION w462d_pass();
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint AS w462d_d4 \gset
SELECT count(*) FROM pdb_cypher('CREATE (:W462DA {k: 8})');
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint - :w462d_d4 AS w462d_direct_again;
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W462D_' ORDER BY 1;
SET plexaridb.tenant_id = 'w462dt';
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint AS w462d_d5 \gset
SELECT count(*) FROM pdb_cypher('CREATE (:W462DA {k: 9, tenant_id: "w462dt"})');
SELECT (pdb_expand_cache_stats()->>'count_rows_direct')::bigint - :w462d_d5 AS w462d_tenant_direct_rows;
RESET plexaridb.tenant_id;
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W462D_' ORDER BY 1;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:W462DA OR n:W462DB OR n:W462DC DETACH DELETE n');
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W462D_' ORDER BY 1;

-- ---------------------------------------------------------------------------
-- Cleanup
-- ---------------------------------------------------------------------------
DELETE FROM pdb_edges WHERE edge_type = 'CSBYPASS_REL';
DELETE FROM pdb_nodes WHERE node_id IN (900010, 900011);

SELECT count(*) FROM pdb_label_counts WHERE label LIKE 'CS%';
