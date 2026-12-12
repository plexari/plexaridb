-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The store built as pdb_graph_store_build() builds it, by this session.
-- The janitor builds the store in every database on its own schedule, and
-- a build that finds another in progress is skipped: it returns false and
-- reports the skip in a notice, and the test loses its own build.  So this
-- waits, up to a minute, until no janitor is connected to the database,
-- then builds.  A false result is tried again when a janitor build came in
-- meanwhile: one is connected, or the build count moved over a graph with
-- nodes (a build over no node publishes an empty store, moves the count and
-- still returns false).  Otherwise false means what it means alone.  It is
-- in public, so a reconnect keeps it.  A regress file includes this file
-- after CREATE EXTENSION, by the path pg_regress passes in PG_ABS_SRCDIR,
-- and scripts/check-bare-store-builds.sh refuses a build call made
-- without it.
CREATE OR REPLACE FUNCTION public.test_store_build() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    builds_before bigint;
    built boolean;
BEGIN
    FOR i IN 1..600 LOOP
        CONTINUE WHEN EXISTS (SELECT 1 FROM pg_stat_activity
                               WHERE backend_type = 'pdb_csr_janitor'
                                 AND datname = current_database())
                      AND pg_sleep(0.1) IS NOT NULL;
        builds_before := (SELECT s.built FROM plexaridb.pdb_store_node_stamp s);
        built := plexaridb.pdb_graph_store_build();  -- bare-build: the helper's own call
        IF built
           OR (NOT EXISTS (SELECT 1 FROM pg_stat_activity
                            WHERE backend_type = 'pdb_csr_janitor'
                              AND datname = current_database())
               AND ((SELECT s.built FROM plexaridb.pdb_store_node_stamp s)
                        IS NOT DISTINCT FROM builds_before
                    OR NOT EXISTS (SELECT 1 FROM plexaridb.pdb_nodes))) THEN
            RETURN built;
        END IF;
        PERFORM pg_sleep(0.1);
    END LOOP;
    RETURN plexaridb.pdb_graph_store_build();  -- bare-build: the helper's own call
END $$;
