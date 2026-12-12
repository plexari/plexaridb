-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Test: User-Defined Cypher Functions
-- ============================================================================

-- Setup: clean state
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ============================================================================
-- 1. Register a simple zero-param function.  A user function's name is two
-- or more identifiers joined by dots: Cypher's own functions own the root
-- namespace, as in Neo4j.
-- ============================================================================
SELECT pdb_register_cypher_function('my.greeting', '''Hello, World!''', 0, 'Returns a greeting');

-- pdb_list_cypher_functions() is defined by the utilities module, which
-- this test does not load, so the listing stays commented out.
-- SELECT func_name, param_count, body, description FROM pdb_list_cypher_functions();

-- Call it from Cypher
SELECT * FROM pdb_cypher('RETURN my.greeting() AS msg');

-- ============================================================================
-- 2. Register a function with parameters
-- ============================================================================
SELECT pdb_register_cypher_function('my.double', '$1 * 2', 1, 'Doubles a number');
SELECT pdb_register_cypher_function('my.add', '$1 + $2', 2, 'Adds two numbers');

-- Call with arguments
SELECT * FROM pdb_cypher('RETURN my.double(21) AS val');
SELECT * FROM pdb_cypher('RETURN my.add(10, 32) AS val');

-- ============================================================================
-- 3. String manipulation UDF
-- ============================================================================
SELECT pdb_register_cypher_function('my.shout', 'toUpper($1) + ''!!!''', 1, 'Shouts a string');

SELECT * FROM pdb_cypher('RETURN my.shout(''hello'') AS val');

-- ============================================================================
-- 4. UDF using built-in functions
-- ============================================================================
SELECT pdb_register_cypher_function('my.initials', 'left($1, 1) + ''. '' + left($2, 1) + ''.''', 2, 'Get initials');

SELECT * FROM pdb_cypher('RETURN my.initials(''John'', ''Doe'') AS val');

-- ============================================================================
-- 5. UDF with CASE expression
-- ============================================================================
SELECT pdb_register_cypher_function('my.classify', 'CASE WHEN $1 >= 90 THEN ''A'' WHEN $1 >= 80 THEN ''B'' WHEN $1 >= 70 THEN ''C'' ELSE ''F'' END', 1, 'Grade classifier');

SELECT * FROM pdb_cypher('RETURN my.classify(95) AS grade');
SELECT * FROM pdb_cypher('RETURN my.classify(85) AS grade');
SELECT * FROM pdb_cypher('RETURN my.classify(42) AS grade');

-- ============================================================================
-- 6. Update (re-register) an existing function
-- ============================================================================
SELECT pdb_register_cypher_function('my.double', '$1 * 3', 1, 'Actually triples now');

SELECT * FROM pdb_cypher('RETURN my.double(10) AS val');

-- pdb_list_cypher_functions() is defined by the utilities module, which
-- this test does not load, so the listing stays commented out.
-- SELECT func_name, param_count, body, description FROM pdb_list_cypher_functions() WHERE func_name = 'my.double';

-- ============================================================================
-- 7. Error: wrong argument count
-- ============================================================================
SELECT * FROM pdb_cypher('RETURN my.add(1) AS val');

-- ============================================================================
-- 8. Error: invalid body
-- ============================================================================
SELECT pdb_register_cypher_function('my.bad', '???!!!', 0);

-- ============================================================================
-- 8b. Error: a name in the root namespace, or not identifiers joined by dots.
-- Each is refused at registration and leaves no row behind.
-- ============================================================================
SELECT pdb_register_cypher_function('greeting', '1', 0);
SELECT pdb_register_cypher_function('', '1', 0);
SELECT pdb_register_cypher_function('my.', '1', 0);
SELECT pdb_register_cypher_function('.greeting', '1', 0);
SELECT pdb_register_cypher_function('my..greeting', '1', 0);
SELECT pdb_register_cypher_function('1my.greeting', '1', 0);
SELECT pdb_register_cypher_function('my.greet-ing', '1', 0);
SELECT pdb_register_cypher_function('my.greeting ', '1', 0);
SELECT pdb_register_cypher_function('my.grüße', '1', 0);
SELECT count(*) AS refused_rows FROM pdb_cypher_udfs
 WHERE func_name IN ('greeting', '', 'my.', '.greeting', 'my..greeting',
                     '1my.greeting', 'my.greet-ing', 'my.greeting ', 'my.grüße',
                     'my.bad');
-- A name of three parts and one with underscores and digits are accepted.
SELECT pdb_register_cypher_function('my.text.twice', '$1 + $1', 1);
SELECT pdb_register_cypher_function('_my.v2_fn', '$1 - 1', 1);
SELECT * FROM pdb_cypher('RETURN my.text.twice(''ab'') AS a, _my.v2_fn(3) AS b');
SELECT pdb_drop_cypher_function('my.text.twice');
SELECT pdb_drop_cypher_function('_my.v2_fn');

-- ============================================================================
-- 9. Drop a function
-- ============================================================================
SELECT pdb_drop_cypher_function('my.greeting');

-- pdb_list_cypher_functions() is defined by the utilities module, which
-- this test does not load, so the listing stays commented out.
-- SELECT func_name FROM pdb_list_cypher_functions() WHERE func_name = 'my.greeting';

-- Error: drop non-existent
SELECT pdb_drop_cypher_function('nonexistent');

-- ============================================================================
-- 10. UDF with nested UDF calls
-- ============================================================================
SELECT pdb_register_cypher_function('my.quad', 'my.double(my.double($1))', 1, 'Quadruples via double');

-- double was re-registered as $1 * 3, so quad(5) = 5*3*3 = 45
SELECT * FROM pdb_cypher('RETURN my.quad(5) AS val');

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT pdb_drop_cypher_function('my.double');
SELECT pdb_drop_cypher_function('my.add');
SELECT pdb_drop_cypher_function('my.shout');
SELECT pdb_drop_cypher_function('my.initials');
SELECT pdb_drop_cypher_function('my.classify');
SELECT pdb_drop_cypher_function('my.quad');

-- pdb_list_cypher_functions() is defined by the utilities module, which
-- this test does not load, so the listing stays commented out.
-- SELECT * FROM pdb_list_cypher_functions();

-- ==============================================================================
-- SQL-level UDF functions
-- ==============================================================================
SELECT pdb_define_function('eval_double', ARRAY['x'], 'SELECT $1 * 2', 'integer') AS define_ok;
SELECT func_name, param_names, return_type FROM pdb_list_user_functions() WHERE func_name = 'eval_double';
SELECT pdb_drop_function('eval_double') AS drop_ok;
