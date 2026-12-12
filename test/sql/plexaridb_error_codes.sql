-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Structured error code support
-- Tests pdb_error_codes() catalog function and PDB error codes in DETAIL field

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Section 1: Error code catalog function exists and returns rows
-- ============================================================================

SELECT count(*) > 0 AS has_error_codes FROM pdb_error_codes();

-- ============================================================================
-- Section 2: Verify catalog has all expected categories
-- ============================================================================

SELECT DISTINCT category FROM pdb_error_codes() ORDER BY category;

-- ============================================================================
-- Section 3: Verify specific error codes exist
-- ============================================================================

SELECT code, description FROM pdb_error_codes()
WHERE code IN (
    'PDB.Parse.SyntaxError',
    'PDB.Constraint.UniqueViolation',
    'PDB.Constraint.ForeignKeyViolation',
    'PDB.Type.Mismatch',
    'PDB.Limit.ResultRows',
    'PDB.Limit.Memory',
    'PDB.NotFound.Node',
    'PDB.Unsupported.Feature',
    'PDB.Internal.Error'
)
ORDER BY code;

-- ============================================================================
-- Section 4: Error code catalog returns correct column types
-- ============================================================================

SELECT
    pg_typeof(code) AS code_type,
    pg_typeof(category) AS category_type,
    pg_typeof(description) AS desc_type
FROM pdb_error_codes()
LIMIT 1;

-- ============================================================================
-- Section 5: Filter by category works
-- ============================================================================

SELECT count(*) AS parse_count FROM pdb_error_codes() WHERE category = 'Parse';
SELECT count(*) AS constraint_count FROM pdb_error_codes() WHERE category = 'Constraint';
SELECT count(*) AS limit_count FROM pdb_error_codes() WHERE category = 'Limit';

-- ============================================================================
-- Section 6: Verify parse error includes PDB error code in DETAIL
-- ============================================================================

-- This should fail with a parse error that includes PDB.Parse.SyntaxError in DETAIL
DO $$
DECLARE
    v_detail text;
BEGIN
    PERFORM pdb_cypher('THIS IS NOT VALID CYPHER !!!');
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
    RAISE NOTICE 'Error SQLSTATE: %', SQLSTATE;
    RAISE NOTICE 'Error message: %', SQLERRM;
    RAISE NOTICE 'Has PDB code in detail: %', v_detail LIKE '%PDB.Parse.SyntaxError%';
END;
$$;

-- ============================================================================
-- Section 7: Verify all codes follow PDB.<Category>.<Subcategory> format
-- ============================================================================

SELECT count(*) AS invalid_format_count
FROM pdb_error_codes()
WHERE code !~ '^PDB\.[A-Z][a-zA-Z]+\.[A-Z][a-zA-Z]+$';

-- ============================================================================
-- Section 8: Total error code count (should be >= 40)
-- ============================================================================

SELECT count(*) >= 40 AS sufficient_codes FROM pdb_error_codes();

-- ==============================================================================
-- Error raising functions
-- ==============================================================================
-- The table of numbered codes the SQL helpers raise: twenty, listed whole
-- or by category.
SELECT count(*) AS numbered_codes FROM pdb_list_error_codes();
SELECT code, message, http_status FROM pdb_list_error_codes('auth');

-- pdb_error looks one up; an unknown code finds no row.
SELECT * FROM pdb_error('QE001');
SELECT count(*) AS unknown_code_rows FROM pdb_error('QE999');

-- pdb_raise_error raises the code's message with the detail appended; an
-- unknown code raises 'Unknown error'.  The message is quoted so its
-- trailing space shows.
DO $$
BEGIN
    PERFORM pdb_raise_error('QE001', 'id 5');
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'raised %: %', SQLSTATE, quote_literal(SQLERRM);
END $$;
DO $$
BEGIN
    PERFORM pdb_raise_error('QE999');
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'raised %: %', SQLSTATE, quote_literal(SQLERRM);
END $$;

-- A code added with pdb_add_error_code is looked up and raised like the rest.
SELECT pdb_add_error_code('QE900', 'Custom refusal', 'custom', 418);
SELECT * FROM pdb_error('QE900');
DO $$
BEGIN
    PERFORM pdb_raise_error('QE900', 'by test');
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'raised %: %', SQLSTATE, quote_literal(SQLERRM);
END $$;
DELETE FROM pdb_error_codes WHERE code = 'QE900';

-- The catalog spans several categories, among them Parse and Constraint.
SELECT count(DISTINCT category) >= 3 AS multiple_categories FROM pdb_error_codes();
SELECT count(*) >= 1 AS has_parse_errors FROM pdb_error_codes() WHERE category = 'Parse';
SELECT count(*) >= 1 AS has_constraint_errors FROM pdb_error_codes() WHERE category = 'Constraint';

-- A specific error code exists.
SELECT count(*) >= 1 AS has_syntax_error FROM pdb_error_codes() WHERE code = 'PDB.Parse.SyntaxError';
