-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Puts the benchmark database back after run.py: row security off on the
-- graph tables, the reading role and its grants gone.  Safe to run twice.
-- The policies the extension installs for itself stay; the last query
-- counts what is left.
SET search_path = plexaridb, public, pg_catalog;
SELECT pdb_disable_rls();
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edge_payload DISABLE ROW LEVEL SECURITY;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'rls_bench_reader') THEN
    DROP OWNED BY rls_bench_reader;
    DROP ROLE rls_bench_reader;
  END IF;
END $$;
SELECT relname, relrowsecurity FROM pg_class
 WHERE relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload') ORDER BY 1;
SELECT count(*) AS policies_left FROM pg_policies WHERE schemaname = 'plexaridb';
