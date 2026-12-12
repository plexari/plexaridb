-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- NULLIF(expr1, expr2) function
-- ==============================================================================
-- NULLIF returns null if expr1 = expr2, otherwise returns expr1.
-- Equivalent to CASE WHEN expr1 = expr2 THEN null ELSE expr1 END.
-- ==============================================================================

SET client_min_messages TO warning;

-- No fixture needed: every case below is a bare RETURN that reads no
-- graph data, so there is no cleanup either.

-- Test 1: Equal integers → null
SELECT * FROM pdb_cypher('RETURN nullif(1, 1) AS r');

-- Test 2: Different integers → first value
SELECT * FROM pdb_cypher('RETURN nullif(1, 2) AS r');

-- Test 3: Equal strings → null
SELECT * FROM pdb_cypher('RETURN nullif("hello", "hello") AS r');

-- Test 4: Different strings → first value
SELECT * FROM pdb_cypher('RETURN nullif("hello", "world") AS r');

-- Test 5: First arg null → null
SELECT * FROM pdb_cypher('RETURN nullif(null, 1) AS r');

-- Test 6: Second arg null → first value
SELECT * FROM pdb_cypher('RETURN nullif(1, null) AS r');

-- Test 7: Boolean equality
SELECT * FROM pdb_cypher('RETURN nullif(true, true) AS r');

-- Test 8: Boolean inequality
SELECT * FROM pdb_cypher('RETURN nullif(true, false) AS r');
