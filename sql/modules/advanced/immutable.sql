-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- immutable.sql
--
-- Apache 2.0, part of the core extension (not the enterprise add-on).
--
-- =============================================================================

-- ============================================================================
-- pdb_immutable_properties — Register properties that cannot be modified
-- ============================================================================
CREATE TABLE IF NOT EXISTS pdb_immutable_props (
    label TEXT NOT NULL,
    prop_name TEXT NOT NULL,
    PRIMARY KEY (label, prop_name)
);

CREATE OR REPLACE FUNCTION pdb_immutable_properties(p_label text, p_properties text[])
RETURNS void
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    prop TEXT;
BEGIN
    FOREACH prop IN ARRAY p_properties LOOP
        INSERT INTO pdb_immutable_props (label, prop_name)
        VALUES (p_label, prop)
        ON CONFLICT (label, prop_name) DO NOTHING;
    END LOOP;
END;
$$;

COMMENT ON FUNCTION pdb_immutable_properties(text, text[]) IS
'Register properties that cannot be modified after node creation for a given label.

Examples:
  SELECT pdb_immutable_properties(''Person'', ARRAY[''ssn'', ''dob'']);
  SELECT * FROM pdb_immutable_props WHERE label = ''Person'';
';
