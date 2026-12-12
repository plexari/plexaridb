-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- The store's first base, at CREATE EXTENSION
-- ============================================================================
-- A transaction reads the base it began with until it ends, but with no
-- base there is nothing to hold, and the first base a build publishes would
-- come in the middle of a scan: such a transaction refuses with a
-- serialization failure instead (gs_ensure_mapped).  So a database starts
-- with an empty base, and the first real build replaces it as any rebuild
-- does.  The new database's first read -- the health check below at the
-- latest -- publishes the empty base itself (plexaridb.store_first_base), as a
-- database copied from a template publishes one on its first read; with
-- that switch off, or where no empty base may be published, the build of
-- the empty graph makes it.  Without the preloaded library the build
-- cannot run; the extension still installs, and the first build makes the
-- base.
--
-- Only a database with no base builds here.  This install script is also
-- re-applied over a live extension (the scripts/migrate-*-tam.sh table
-- access method swaps, an upgrade by hand), and a build there would
-- rebuild the whole graph every time the script runs.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_graph_store_health() WHERE loaded) THEN
        PERFORM pdb_graph_store_build();
    END IF;
EXCEPTION
    WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
    WHEN OTHERS THEN
        RAISE NOTICE 'the graph store has no base yet: %', SQLERRM;
END
$$;
