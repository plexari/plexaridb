-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- No index on the edge topology table is a key-column prefix of another
-- ==============================================================================
-- An index on plexaridb.pdb_edges_topology whose key columns are a leading
-- prefix of another index's key columns, with the same uniqueness and no
-- partial predicate, finds no row the wider index cannot find.  It costs
-- space and write time and buys nothing: the planner can use the wider
-- index for every query the narrower one serves.
--
-- The query compares KEY columns only (pg_index.indnkeyatts), so two
-- indexes that differ solely by an INCLUDE payload count as a redundant
-- pair; comparing the full column lists would let that pair through.
--
-- The assertion is that the count is zero, not that it stays below a
-- baseline.  sql/indexes.toml is the one place that decides this table's
-- index set, and it declares no redundant pair, so any row here is an
-- index added outside it.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET client_min_messages = notice;

-- Expected: 0.  Each row is a pair whose narrower index is redundant.
SELECT count(*) = 0 AS no_prefix_redundant_indexes,
       count(*) AS pairs
FROM pg_index ni
JOIN pg_class n ON n.oid = ni.indexrelid
JOIN pg_index wi ON wi.indrelid = ni.indrelid AND wi.indexrelid <> ni.indexrelid
JOIN pg_class w ON w.oid = wi.indexrelid
JOIN pg_class t ON t.oid = ni.indrelid
JOIN pg_namespace s ON s.oid = t.relnamespace
WHERE s.nspname = 'plexaridb'
  AND t.relname = 'pdb_edges_topology'
  AND ni.indisunique = wi.indisunique
  AND ni.indpred IS NULL AND wi.indpred IS NULL
  AND (ni.indnkeyatts < wi.indnkeyatts
       OR (ni.indnkeyatts = wi.indnkeyatts AND n.relname < w.relname))
  AND (ni.indkey::int2[])[0:ni.indnkeyatts-1]
      = (wi.indkey::int2[])[0:ni.indnkeyatts-1];

-- The two (graph_id, node, edge_type) indexes that sql/indexes.toml lists
-- as removed must stay absent, under any table: each duplicated the key
-- columns of a covering index the manifest also removes.
SELECT count(*) = 0 AS graph_prefix_pair_absent
FROM pg_class c JOIN pg_namespace s ON s.oid = c.relnamespace
WHERE s.nspname = 'plexaridb'
  AND c.relname IN ('idx_pdb_edges_graph_from_type',
                    'idx_pdb_edges_graph_to_type');
