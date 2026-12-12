-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Turns on the core row-security policies and creates the one role run.py
-- reads as.  Run it against the benchmark database before run.py, then
-- rebuild the graph store (pdb_graph_store_build) so the store records the
-- policies' node groups; a store built with row security off answers the
-- role's reads by SQL instead.  cleanup.sql undoes all of it.
SET search_path = plexaridb, public, pg_catalog;
SELECT pdb_enable_rls();
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'rls_bench_reader') THEN
    CREATE ROLE rls_bench_reader NOLOGIN;
  END IF;
END $$;
SELECT pdb_grant_tenant_access('rls_bench_reader');
SELECT relname, relrowsecurity FROM pg_class
 WHERE relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload') ORDER BY 1;
SELECT count(*) AS policies FROM pg_policies WHERE schemaname = 'plexaridb';
