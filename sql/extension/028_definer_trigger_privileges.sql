-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ---------------------------------------------------------------------------
-- No role may fire a SECURITY DEFINER trigger function at will.
--
-- The functions that maintain the count store, the scope junctions, the
-- epochs and the change log run as the owner, so that a tenant's write
-- keeps them right without the tenant holding a grant on them.  PostgreSQL
-- checks EXECUTE on a trigger function only at CREATE TRIGGER.  With the
-- default EXECUTE for PUBLIC, a role could attach one to a table of its own
-- -- a temp table will do -- and fire it as the owner: the count store's
-- truncate reset, fired that way, zeroed every tenant's counts.
--
-- Revoked here, last in the install script, for every such function this
-- extension defines.  Firing on the extension's own tables checks nothing,
-- so the triggers keep working.  pdb_grant_tenant_access revokes them again
-- after its grant of EXECUTE on all functions.  A runtime module or an
-- add-on that defines one revokes it beside the definition.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    fn regprocedure;
BEGIN
    FOR fn IN
        SELECT p.oid::regprocedure
        FROM pg_catalog.pg_proc p
        WHERE p.pronamespace = 'plexaridb'::regnamespace
          AND p.prosecdef
          AND p.prorettype = 'pg_catalog.trigger'::regtype
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC', fn);
    END LOOP;
END $$;
