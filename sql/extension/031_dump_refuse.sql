-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- A dump that would lose rows refuses
-- ============================================================================
-- pg_dump writes the rows of an extension's table only when the table is
-- marked with pg_extension_config_dump, and it loads marked tables in an
-- order that foreign keys alone decide.  A table whose rows reference
-- nodes through a trigger, as pdb_external_ids does, would be loaded
-- before the graph and its restore would fail; so would rows that name
-- objects by an identifier of this database.  Left unmarked, such rows
-- would vanish from the dump without a word.
--
-- Such a table is marked with a condition that calls this function
-- (sql/dump_manifest.toml, class "refuse").  pg_dump evaluates the
-- condition once for each row, so an empty table costs nothing and a
-- table that holds rows fails the dump, with the reason and the pg_dump
-- option that leaves the table out on purpose.  The marks
-- themselves are generated (sql/generated/dump_marks.sql) and run at the
-- end of this script.
CREATE OR REPLACE FUNCTION _pdb_dump_refuse(p_table TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION 'pg_dump cannot carry the rows of plexaridb.%', p_table
        USING ERRCODE = 'feature_not_supported',
              DETAIL = 'A dump cannot yet restore these rows in a working state, and leaving them out unasked would lose them.',
              HINT = format('To dump without them, pass --exclude-table-data=plexaridb.%s to pg_dump.', p_table);
END;
$$;

COMMENT ON FUNCTION _pdb_dump_refuse(TEXT) IS
'Raises an error naming a table whose rows pg_dump cannot restore in a working order. Called from that table''s dump condition, so a dump fails rather than lose the rows.';
