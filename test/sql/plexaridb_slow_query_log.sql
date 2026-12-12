-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Slow query logging for Cypher: the threshold setting, the log table,
-- its entries, clearing it and the limit on how many entries a read returns.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: strip est-rows from Cypher EXPLAIN output for deterministic tests
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;


-- ====================================================================
-- Setup: ensure clean state
-- ====================================================================
DO $$ BEGIN PERFORM pdb_slow_query_clear(); END $$;

-- ====================================================================
-- Test 1: Default threshold is 0 (disabled)
-- ====================================================================
SHOW plexaridb.slow_query_threshold_ms;

-- ====================================================================
-- Test 2: Slow query log is empty with threshold=0
-- ====================================================================
SELECT pdb_cypher('CREATE (n:SlowLog294 {name: "node_a", val: 1})');
SELECT count(*) AS log_when_disabled FROM pdb_slow_query_log(100);

-- ====================================================================
-- Test 3: Enable slow query logging (0.001 ms = 1 microsecond, logs everything)
-- ====================================================================
SET plexaridb.slow_query_threshold_ms = 0.001;

-- ====================================================================
-- Test 4: Queries exceeding threshold are logged
-- ====================================================================
SELECT pdb_cypher('CREATE (n:SlowLog294 {name: "node_b", val: 2})');
SELECT pdb_cypher('CREATE (n:SlowLog294 {name: "node_c", val: 3})');
SELECT pdb_cypher('MATCH (n:SlowLog294) RETURN n.name AS name ORDER BY n.name');

-- Check that log has entries
SELECT count(*) > 0 AS has_entries FROM pdb_slow_query_log(100);

-- ====================================================================
-- Test 5: Log entries contain expected fields
-- ====================================================================
SELECT
    (result->>'id') IS NOT NULL AS has_id,
    (result->>'query') IS NOT NULL AS has_query,
    (result->>'elapsed_ms') IS NOT NULL AS has_elapsed,
    (result->>'rows') IS NOT NULL AS has_rows,
    (result->>'logged_at') IS NOT NULL AS has_timestamp
FROM pdb_slow_query_log(1) AS result
LIMIT 1;

-- ====================================================================
-- Test 6: Clear the log and verify
-- ====================================================================
SELECT pdb_slow_query_clear() > 0 AS cleared_entries;
SELECT count(*) AS after_clear FROM pdb_slow_query_log(100);

-- ====================================================================
-- Test 7: With threshold=0 (disabled), queries should NOT be logged
-- ====================================================================
SET plexaridb.slow_query_threshold_ms = 0;
SELECT pdb_cypher('MATCH (n:SlowLog294) RETURN count(n) AS cnt');
SELECT count(*) AS log_count_disabled FROM pdb_slow_query_log(100);

-- ====================================================================
-- Test 8: EXPLAIN queries should NOT be logged (even with logging on)
-- ====================================================================
SET plexaridb.slow_query_threshold_ms = 0.001;
DO $$ BEGIN PERFORM pdb_slow_query_clear(); END $$;
SELECT _test_cypher_explain('EXPLAIN MATCH (n:SlowLog294) RETURN n.name');
SELECT count(*) AS explain_not_logged FROM pdb_slow_query_log(100);

-- ====================================================================
-- Test 9: two queries in a row are both logged
-- ====================================================================
DO $$ BEGIN PERFORM pdb_slow_query_clear(); END $$;
SELECT pdb_cypher('CREATE (n:SlowLog294 {name: "first"})');
SELECT pdb_cypher('CREATE (n:SlowLog294 {name: "second"})');
-- Both queries are logged.  The order is not checked: it depends on timing.
SELECT count(*) >= 2 AS both_logged
FROM pdb_slow_query_log(10) AS result
WHERE result->>'query' LIKE '%SlowLog294%';

-- cypher_timed returns JSONB with timing
SELECT jsonb_typeof(pdb_cypher_timed('MATCH (n) RETURN count(n) AS c')) AS timed_type;
SELECT pdb_cypher_timed('MATCH (n) RETURN count(n) AS c')->>'status' AS timed_status;
SELECT CASE WHEN (pdb_cypher_timed('MATCH (n) RETURN count(n) AS c')->>'elapsed_ms')::float >= 0 THEN true ELSE false END AS elapsed_nonneg;

-- query_log_stats returns JSONB
SELECT jsonb_typeof(pdb_query_log_stats()) AS stats_type;
SELECT pdb_query_log_stats() ? 'by_status' AS has_by_status;

-- timed_out_queries returns set
SELECT count(*) AS timed_out FROM pdb_timed_out_queries();

-- query_log_clear resets log
SELECT count(*) > 0 AS query_log_held FROM pdb_query_log;
DO $$ BEGIN PERFORM pdb_query_log_clear(); END $$;
SELECT count(*) AS query_log_left FROM pdb_query_log;

-- ==============================================================================
-- Explain log functions
-- ==============================================================================
-- pdb_explain_log is a TABLE, not a function.  The reader functions are
-- pdb_explain_recent(limit) and pdb_explain_slow_queries(threshold_ms).
SELECT count(*) AS explain_recent FROM pdb_explain_recent(5);
SELECT count(*) AS explain_slow FROM pdb_explain_slow_queries(100);

-- ====================================================================
-- Cleanup
-- ====================================================================
SET plexaridb.slow_query_threshold_ms = 0;
DO $$ BEGIN PERFORM pdb_slow_query_clear(); END $$;
SELECT pdb_cypher('MATCH (n:SlowLog294) DELETE n');

-- ============================================================================
-- Redaction: two similarly named functions that do DIFFERENT things
-- ============================================================================
-- pdb_redact_query (C, in the extension) redacts ALL string and numeric
-- literals.  pdb_redact_query_properties (PL/pgSQL, in sql/modules)
-- redacts only queries that can touch a REGISTERED sensitive property.
--
-- Both functions belong to the core extension.  The two must keep
-- distinct names: a module function named pdb_redact_query would collide
-- with the C one, and its CREATE OR REPLACE would fail and stop the
-- install script.
--
-- These assertions hold BOTH behaviors and the fact that they are
-- distinct: if a module function ever takes the C function's name, the
-- literal-redaction assertion changes and this test fails.

-- The C function redacts every literal, registration irrelevant.
SELECT pdb_redact_query('MATCH (n {name: ''Alice''}) WHERE n.age > 30 RETURN n')
         AS c_redacts_all_literals;

-- ...and it is genuinely the C one at runtime, not a module override.
SELECT l.lanname AS redact_query_lang
FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
WHERE p.proname = 'pdb_redact_query';

-- The property-driven function masks a query that names a registered
-- key, every literal in it, and leaves one that does not alone.
SELECT pdb_add_sensitive_property('vsecret') IS NOT NULL AS registered;

SELECT pdb_redact_query_properties(
         'CREATE (u:User {vsecret: ''hunter2'', vkeep: ''Alice''})')
         AS props_masks_query_naming_key;
SELECT pdb_redact_query_properties(
         'CREATE (u:User {vkeep: ''Alice'', n: 7})')
         AS props_keeps_other_query;

-- Every form a sensitive value can take.  No rule that masks the
-- expression after the key is sound (the value can come before the key or
-- behind an alias), so a query that names the key is masked whole: each
-- line shows the query and what is logged, and no hunter value may stay.
CREATE TEMP TABLE props_forms(form text, q text);
INSERT INTO props_forms VALUES
  ('negative',      'CREATE (u {vsecret: -4201})'),
  ('float',         'CREATE (u {vsecret: 42.01})'),
  ('exponent',      'CREATE (u {vsecret: 4201e3})'),
  ('list',          'CREATE (u {vsecret: [''hunter1'', ''hunter2'']})'),
  ('map',           'CREATE (u {vsecret: {pin: 4201, word: "hunter3"}})'),
  ('escaped quote', 'CREATE (u {vsecret: ''hun\''ter4''})'),
  ('doubled quote', 'CREATE (u {vsecret: "hun\"ter5"})'),
  ('backtick key',  'CREATE (u {`vsecret`: ''hunter6''})'),
  ('upper case',    'MATCH (n) WHERE n.VSECRET = ''hunter7'' RETURN n'),
  ('equals',        'MATCH (n) WHERE n.vsecret = ''hunter8'' RETURN n'),
  ('reversed',      'MATCH (n) WHERE ''hunter9'' = n.vsecret RETURN n'),
  ('not equal',     'MATCH (n) WHERE n.vsecret <> ''hunter10'' RETURN n'),
  ('in list',       'MATCH (n) WHERE n.vsecret IN [''hunter11'', ''hunter12''] RETURN n'),
  ('starts with',   'MATCH (n) WHERE n.vsecret STARTS WITH ''hunter13'' RETURN n'),
  ('set',           'MATCH (n) SET n.vsecret = ''hunter14'''),
  ('set map',       'MATCH (n) SET n += {vsecret: ''hunter15''}'),
  ('expression',    'CREATE (u {vsecret: ''hunter16'' + toString(4201)})'),
  ('alias',         'MATCH (n) WITH n.vsecret AS s WHERE s = ''hunter17'' RETURN s'),
  ('string key',    'MATCH (n) WHERE n[''vsecret''] = ''hunter18'' RETURN n'),
  ('escaped key',   'MATCH (n) WHERE n[''vsec\u0072et''] = ''hunter19'' RETURN n'),
  ('computed key',  'MATCH (n) SET n[$k] = ''hunter20'''),
  ('procedure',     'MATCH (n) CALL apoc.create.setProperty(n, $k, ''hunter21'') YIELD node RETURN 1'),
  ('dotted function', 'RETURN apoc.map.setKey({}, $k, ''hunter22'')'),
  ('comment',       'RETURN 1 /* vsecret was hunter23 */'),
  ('lexer stops',   'MATCH (n) WHERE n.k = ''hunter24'' ¤'),
  ('parameter',     'CREATE (u {vsecret: $p})'),
  ('flags',         'CREATE (u {vsecret: true, b: false, c: null})'),
  ('case subscript', 'MATCH (u) WHERE CASE WHEN true THEN u END[''vsec'' + ''ret''] = ''hunter25'' RETURN u'),
  ('keyword variable', 'WITH u AS end WHERE end[''vsec'' + ''ret''] = ''hunter26'' RETURN u'),
  ('list literal',  'RETURN [''hunter27'', 4201]'),
  ('properties',    'MATCH (n) WHERE toString(properties(n)) CONTAINS ''hunter28'' RETURN n'),
  ('keys',          'MATCH (n) WHERE size(keys(n)) = 4201 RETURN n'),
  ('to string',     'MATCH (n) WHERE toStringOrNull(n) CONTAINS ''hunter29'' RETURN n'),
  ('map projection', 'MATCH (n) WITH n {.*} AS m RETURN m = {x: ''hunter30''}'),
  ('signed',        'MATCH (n) WHERE n.vsecret = - 4201 RETURN 4201 - 4201, f(-4201)'),
  ('multi-line',    'MATCH (n)' || chr(10) || '  WHERE n.vsecret = ''hunter31'' // note' || chr(10) || 'RETURN n');
SELECT form, pdb_redact_query_properties(q) AS logged FROM props_forms ORDER BY form;
SELECT count(*) AS hunters_left
FROM props_forms
WHERE strpos(pdb_redact_query_properties(q), 'hunter') > 0
   OR strpos(pdb_redact_query_properties(q), '4201') > 0;
-- The differential: every query above is masked, to the tokens
-- pdb_redact_query leaves, with true, false and null masked as well.  A
-- query that cannot touch the key (no key text, no escape, no brackets
-- but one plain index, nothing that reads all properties, no procedure or
-- dotted function) comes back unchanged.
SELECT form AS not_masked_as_c
FROM props_forms f
WHERE (SELECT array_agg(x ORDER BY o1, o2) FROM (
          SELECT t.ord AS o1, r.ord AS o2, r.token_type || ':' || r.token_value AS x
          FROM pdb_cypher_lex(pdb_redact_query(f.q)) WITH ORDINALITY AS t(token_type, token_value, line, col, ord)
          CROSS JOIN LATERAL pdb_cypher_lex(
              CASE WHEN t.token_type IN ('TRUE', 'FALSE', 'NULL') THEN '***' ELSE t.token_value END)
              WITH ORDINALITY AS r(token_type, token_value, line, col, ord)
          WHERE t.token_type <> 'EOF' AND r.token_type <> 'EOF') s)
      IS DISTINCT FROM
      (SELECT array_agg(token_type || ':' || token_value ORDER BY ord)
       FROM pdb_cypher_lex(pdb_redact_query_properties(f.q)) WITH ORDINALITY
            AS t(token_type, token_value, line, col, ord)
       WHERE token_type <> 'EOF');
SELECT q AS changed_though_untouched
FROM (VALUES ('MATCH (n {name: ''Alice''}) RETURN n.age + 1, l[0], m[''k''] // note'),
             ('RETURN size(l), toUpper(''x''), {a: 1}.a, [7], true, -3')) v(q)
WHERE pdb_redact_query_properties(q) IS DISTINCT FROM q;

-- A registered key holding a backtick can be spelled with the backtick
-- doubled, so its text never appears: every query is masked while it is
-- registered.
SELECT pdb_add_sensitive_property('v`tick') IS NOT NULL AS registered_tick;
SELECT pdb_redact_query_properties('CREATE (u {`v``tick`: ''hunter32''})') AS tick_key;
SELECT pdb_redact_query_properties('RETURN ''hunter33''') AS any_query_with_tick_key;
SELECT pdb_remove_sensitive_property('v`tick') IS NOT NULL AS unregistered_tick;
DROP TABLE props_forms;

-- Same input through the C function: everything goes, including vkeep.
SELECT pdb_redact_query(
         'CREATE (u:User {vsecret: ''hunter2'', vkeep: ''Alice''})')
         AS c_redacts_both;

-- The C function masks literals only.  Names keep their digits: a
-- variable, a property key and a label (n2, v20, Label3), a
-- backtick-quoted name with digits, quotes or a doubled backtick in it,
-- and parameters by name or number.  Numbers (integer, negative, decimal,
-- scientific, hexadecimal) and strings in either quote are masked, an
-- escaped quote inside one included.
SELECT pdb_redact_query(
         'MATCH (n2:Label3 {v20: 42})-[:R1*1..3]->(`m 7''x`) '  -- label-absent: text for the redactor, never run
         || 'WHERE n2.v20 > -17 AND n2.w = 3.5e-2 AND n2.h = 0x1F '
         || 'AND n2.s = "s3cr\"et" AND n2.t = ''p4ss\''word'' '
         || 'AND n2.p = $p1 AND n2.q = $2 AND `a``9`.k = 8 RETURN n2.v20')
         AS c_masks_literals_only;

-- A string or backtick-quoted name left open, or a character the lexer
-- does not know, masks the rest of the text.
SELECT pdb_redact_query('MATCH (n) WHERE n.s = ''open 123 RETURN n') AS open_string;
SELECT pdb_redact_query('MATCH (`open 123) WHERE n.s = 456 RETURN n') AS open_name;

-- A backslash before a backtick inside a backtick-quoted name escapes it,
-- as in the lexer; the name runs on to the next backtick, and the string
-- after it is masked.
SELECT pdb_redact_query('MATCH (n) RETURN n AS `a\` x `, ''secret'' AS `z`') AS backslash_backtick;

-- 1.e5 is masked whole, though the lexer reads it as 1, a dot and e5.
SELECT pdb_redact_query('RETURN 1.e5 AS v') AS dot_exponent;

-- A minus that negates a number is masked with it; a subtraction keeps
-- its sign.
SELECT pdb_redact_query('RETURN -5, 3 - 5, [-1], f(- 3), a -6, CASE WHEN x THEN 1 END - 2')
         AS signed_numbers;

-- A comment keeps its markers and loses its body: a block comment, an
-- empty one, a line comment, one left open, and one before a character
-- the lexer stops on.
SELECT pdb_redact_query('RETURN 1 /* ''secret'' */ AS v') AS block_comment;
SELECT pdb_redact_query('RETURN 1 /**/ AS v //') AS empty_comments;
SELECT pdb_redact_query('// secret' || chr(10) || 'RETURN 1 // secret 2' || chr(10) || 'AS v')
         AS line_comments;
SELECT pdb_redact_query('RETURN 1 AS v /* secret') AS open_comment;
SELECT pdb_redact_query('RETURN 1 /* secret */ ¤') AS comment_before_error;

-- The redactor against the lexer.  For each query of a corpus of quotes,
-- escapes, backticks, comments, numbers and parameters, the redacted text
-- lexes to the same tokens as the query, but for each literal: a string
-- becomes the string '***' in its own quote, a number the tokens of ***.
-- A query listed here is the redactor's answer to the lexer; none may come
-- back.
CREATE TEMP TABLE redact_corpus(q text);
INSERT INTO redact_corpus VALUES
  ('MATCH (n) RETURN n AS `a\` x `, ''secret'' AS `z`'),
  ('MATCH (`a``b` {k: ''secret''}) RETURN `a``b`.v20, "secret"'),
  ('RETURN "dq \" secret" AS a, ''sq \'' secret'' AS b'),
  ('RETURN "a\\" AS `b''c`, ''secret'' AS d'),
  ('RETURN ''`//'' AS x, ''secret'' AS y, "/*" AS z'),
  ('// ''not a literal'' secret 4242' || chr(10) || 'RETURN ''secret'' /* "x" secret 4242 */ , 4242'),
  ('MATCH (n:Label3)-[:R1*1..3]->(m) WHERE n.v20 = 0x1F OR n.v = 0o17 OR n.w = 0b101 RETURN 1.5e-3, 42, 1e10, -7'),  -- label-absent: text for the redactor, never run
  ('MATCH (n) WHERE n.p = $p1 AND n.q = $2 AND n.s STARTS WITH ''secret'' RETURN n'),
  ('RETURN [1, 2.5, ''x''], {a: "y", b: 3}, 7..9, `\``'),
  ('RETURN -5, 3 - 5, [-1], {k: -2}, f(-3), a -6, - 7, CASE WHEN x THEN 1 END - 2, true - 1, $p - 4, (n)-[r]-(m)');
SELECT q AS lexes_differently
FROM redact_corpus c
WHERE (SELECT array_agg(x ORDER BY o1, o2) FROM (
          SELECT t.ord AS o1, 0::bigint AS o2, t.token_type || ':' || t.token_value AS x
          FROM (SELECT l.*, lag(l.token_type) OVER (ORDER BY l.ord) AS prev_type,
                       lead(l.token_type) OVER (ORDER BY l.ord) AS next_type
                FROM pdb_cypher_lex(c.q) WITH ORDINALITY AS l(token_type, token_value, line, col, ord)) t
          WHERE t.token_type NOT IN ('STRING', 'INTEGER', 'FLOAT', 'EOF')
            -- a minus that negates a number is masked with it
            AND NOT (t.token_type = 'DASH' AND t.next_type IN ('INTEGER', 'FLOAT')
                     AND (t.prev_type IS NULL
                          OR t.prev_type NOT IN ('IDENT', 'PARAM', 'STRING', 'INTEGER', 'FLOAT', 'TRUE',
                                                 'FALSE', 'NULL', 'RPAREN', 'RBRACKET', 'RBRACE', 'END')))
          UNION ALL
          SELECT t.ord, r.ord, r.token_type || ':' || r.token_value
          FROM pdb_cypher_lex(c.q) WITH ORDINALITY AS t(token_type, token_value, line, col, ord)
          CROSS JOIN LATERAL pdb_cypher_lex(
              CASE WHEN t.token_type = 'STRING'
                   THEN left(t.token_value, 1) || '***' || left(t.token_value, 1)
                   ELSE '***' END)
              WITH ORDINALITY AS r(token_type, token_value, line, col, ord)
          WHERE t.token_type IN ('STRING', 'INTEGER', 'FLOAT') AND r.token_type <> 'EOF') s)
      IS DISTINCT FROM
      (SELECT array_agg(token_type || ':' || token_value ORDER BY ord)
       FROM pdb_cypher_lex(pdb_redact_query(c.q)) WITH ORDINALITY
            AS t(token_type, token_value, line, col, ord)
       WHERE token_type <> 'EOF');
-- Every corpus query lexes to the end, so the comparison above covers all
-- of it ...
SELECT count(*) AS corpus_queries,
       count(*) FILTER (WHERE EXISTS (
           SELECT 1 FROM pdb_cypher_lex(q) t WHERE t.token_type = 'ERROR')) AS lex_errors
FROM redact_corpus;
-- ... and no secret survives in any of them, nor in queries the lexer
-- stops on.
SELECT count(*) AS secrets_left
FROM (SELECT q FROM redact_corpus
      UNION ALL VALUES ('RETURN ''secret'), ('RETURN `a , ''secret'''),
                       (E'RETURN é, ''secret'', 4242'), ('RETURN 0x, ''secret''')) c(q)
WHERE strpos(pdb_redact_query(q), 'secret') > 0
   OR strpos(pdb_redact_query(q), '4242') > 0;
DROP TABLE redact_corpus;

SELECT pdb_remove_sensitive_property('vsecret') IS NOT NULL AS unregistered;
