-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- A filter operand that does not change from row to row is folded:
-- computed once instead of once per row.
--
-- A WHERE comparison whose one side references no row variable (e.g.
-- `n.k > 2 + 3`, or `n.t > datetime() - duration('P30D')`) is evaluated once
-- per filter scan instead of once per row. This must be behaviour-neutral:
-- the folded form returns exactly what the equivalent constant-literal form
-- returns. Folding saves re-evaluating the operand per row; this test pins
-- correctness, not timing.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Test data under this file's own label and id range.
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['InvFold'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 13900000 + i, 'InvFold', ARRAY['InvFold'],
       jsonb_build_object('k', i)
FROM generate_series(1, 100) AS i;

-- ====================================================================
-- 1. An arithmetic operand that is the same for every row returns the
--    same rows as the precomputed literal.  k runs 1..100, so k > 5
--    keeps 95 rows.
-- ====================================================================
SELECT
  (SELECT count(*) FROM pdb_cypher(
      'MATCH (n:InvFold) WHERE n.k > 5 RETURN n.k')) AS lit_gt_5,
  (SELECT count(*) FROM pdb_cypher(
      'MATCH (n:InvFold) WHERE n.k > 2 + 3 RETURN n.k')) AS fold_gt_2plus3,
  (SELECT count(*) FROM pdb_cypher(
      'MATCH (n:InvFold) WHERE n.k > 10 - 5 RETURN n.k')) AS fold_gt_10minus5;
-- Expect all three = 95.

-- ====================================================================
-- 2. The row-invariant operand on the left side returns the same count:
--    operand order does not matter.
--    5 < n.k  == n.k > 5  → 95 rows.
-- ====================================================================
SELECT
  (SELECT count(*) FROM pdb_cypher(
      'MATCH (n:InvFold) WHERE 2 + 3 < n.k RETURN n.k')) AS fold_left_operand;
-- Expect 95.

-- ====================================================================
-- 3. Folding must not leak a stale value across rows: an invariant
--    boundary at the very top and bottom of the range returns the
--    expected counts (0 and all), so the folded value is right for every
--    row, not just the first.
-- ====================================================================
SELECT
  (SELECT count(*) FROM pdb_cypher(
      'MATCH (n:InvFold) WHERE n.k > 50 + 50 RETURN n.k')) AS none_gt_100,
  (SELECT count(*) FROM pdb_cypher(
      'MATCH (n:InvFold) WHERE n.k > 1 - 1 RETURN n.k'))   AS all_gt_0;
-- Expect 0 and 100.

-- ====================================================================
-- 4. A cutoff computed by arithmetic, the shape of a time-window filter
--    such as `n.t > datetime() - duration('P30D')`.  Each node holds an
--    integer stand-in for a timestamp, and the folded cutoff is compared
--    with the same bound written as a literal.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['InvFoldT'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 13950000 + i, 'InvFoldT', ARRAY['InvFoldT'],
       jsonb_build_object('k', i, 'ts', (1000 + i))   -- monotonically increasing int "timestamp"
FROM generate_series(1, 100) AS i;

-- The cutoff folds once; ts runs 1001..1100, so ts > 1050 keeps 50 rows.
-- The folded and the literal forms must agree.
SELECT
  (SELECT count(*) FROM pdb_cypher(
      'MATCH (n:InvFoldT) WHERE n.ts > 1050 RETURN n.k'))         AS lit_cutoff,
  (SELECT count(*) FROM pdb_cypher(
      'MATCH (n:InvFoldT) WHERE n.ts > 1000 + 50 RETURN n.k'))    AS fold_cutoff;
-- Expect both = 50.

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['InvFold'];
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['InvFoldT'];
