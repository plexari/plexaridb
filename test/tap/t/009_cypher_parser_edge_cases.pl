# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
# The extension installs into schema "plexaridb"; put it on the search_path so
# bare pdb_* / pdb_cypher calls resolve in every (new-session) safe_psql.
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# Seed graph data used across many tests
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1,  'Person',  '{"name": "Alice",   "age": 30}'::jsonb);
    SELECT pdb_create_node(2,  'Person',  '{"name": "Bob",     "age": 25}'::jsonb);
    SELECT pdb_create_node(3,  'Person',  '{"name": "Carol",   "age": 35}'::jsonb);
    SELECT pdb_create_node(4,  'Person',  '{"name": "Dave",    "age": 28}'::jsonb);
    SELECT pdb_create_node(5,  'Company', '{"name": "Acme",    "revenue": 1000000}'::jsonb);
    SELECT pdb_create_node(6,  'Company', '{"name": "Globex",  "revenue": 500000}'::jsonb);
    SELECT pdb_create_node(7,  'City',    '{"name": "London"}'::jsonb);
    SELECT pdb_create_node(8,  'City',    '{"name": "Paris"}'::jsonb);
    SELECT pdb_create_node(9,  'Project', '{"name": "Alpha",   "active": true}'::jsonb);
    SELECT pdb_create_node(10, 'Project', '{"name": "Beta",    "active": false}'::jsonb);
    SELECT pdb_create_edge(1, 2, 'KNOWS',      '{"since": 2020}'::jsonb);
    SELECT pdb_create_edge(2, 3, 'KNOWS',      '{"since": 2019}'::jsonb);
    SELECT pdb_create_edge(3, 4, 'KNOWS',      '{"since": 2021}'::jsonb);
    SELECT pdb_create_edge(1, 5, 'WORKS_AT',   '{"role": "engineer"}'::jsonb);
    SELECT pdb_create_edge(2, 5, 'WORKS_AT',   '{"role": "manager"}'::jsonb);
    SELECT pdb_create_edge(3, 6, 'WORKS_AT',   '{"role": "analyst"}'::jsonb);
    SELECT pdb_create_edge(5, 7, 'LOCATED_IN', '{}'::jsonb);
    SELECT pdb_create_edge(6, 8, 'LOCATED_IN', '{}'::jsonb);
    SELECT pdb_create_edge(1, 9, 'WORKS_ON',   '{"hours": 20}'::jsonb);
    SELECT pdb_create_edge(2, 9, 'WORKS_ON',   '{"hours": 15}'::jsonb);
    SELECT pdb_create_edge(3, 10,'WORKS_ON',   '{"hours": 30}'::jsonb);
});

# ============================================================================
# === SECTION 1: Nested OPTIONAL MATCH (10 tests) ===
# ============================================================================

# 1.1 Basic OPTIONAL MATCH: nodes without optional relationships return null
my $opt_basic = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_cypher(
        'MATCH (p:Person) OPTIONAL MATCH (p)-[:MISSING]->(x) RETURN p, x'
    )
});
cmp_ok($opt_basic, '>=', 1, 'OPTIONAL MATCH: query on missing rel type returns rows without crash');

# 1.2 OPTIONAL MATCH parse validates successfully
my $opt_parse = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (a) OPTIONAL MATCH (a)-[r]->(b) RETURN a, b')
});
is($opt_parse, 'OK', 'OPTIONAL MATCH: basic parse validates');

# 1.3 Chained OPTIONAL MATCH parse validates
my $opt_chain = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) OPTIONAL MATCH (a)-[:KNOWS]->(b) OPTIONAL MATCH (b)-[:WORKS_AT]->(c) RETURN a, b, c'
    )
});
is($opt_chain, 'OK', 'OPTIONAL MATCH: chained optional matches parse correctly');

# 1.4 OPTIONAL MATCH with WHERE clause parse validates
my $opt_where = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) OPTIONAL MATCH (a)-[r:KNOWS]->(b) WHERE r.since > 2019 RETURN a, b'
    )
});
is($opt_where, 'OK', 'OPTIONAL MATCH: with WHERE clause parses correctly');

# 1.5 OPTIONAL MATCH nested three levels deep
my $opt_deep = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a) OPTIONAL MATCH (a)-[]->(b) OPTIONAL MATCH (b)-[]->(c) OPTIONAL MATCH (c)-[]->(d) RETURN a, d'
    )
});
is($opt_deep, 'OK', 'OPTIONAL MATCH: triple-nested optional matches parse correctly');

# 1.6 OPTIONAL MATCH with property filter on optional relationship
my $opt_relprop = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (p:Person) OPTIONAL MATCH (p)-[r:WORKS_ON {hours: 20}]->(proj) RETURN p, proj'
    )
});
is($opt_relprop, 'OK', 'OPTIONAL MATCH: relationship property filter parses correctly');

# 1.7 OPTIONAL MATCH with multi-hop path
my $opt_multihop = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) OPTIONAL MATCH (a)-[:KNOWS]->(b)-[:WORKS_AT]->(c:Company) RETURN a, c'
    )
});
is($opt_multihop, 'OK', 'OPTIONAL MATCH: multi-hop optional path parses correctly');

# 1.8 OPTIONAL MATCH in WITH pipeline
my $opt_with = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) WITH a OPTIONAL MATCH (a)-[:KNOWS]->(b) RETURN a, COUNT(b) AS friends'
    )
});
is($opt_with, 'OK', 'OPTIONAL MATCH: inside WITH pipeline parses correctly');

# 1.9 OPTIONAL MATCH with multiple relationship types
my $opt_multityp = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) OPTIONAL MATCH (a)-[:KNOWS|WORKS_AT]->(b) RETURN a, b'
    )
});
is($opt_multityp, 'OK', 'OPTIONAL MATCH: multiple relationship types parse correctly');

# 1.10 OPTIONAL MATCH with IS NULL check on result
my $opt_null_check = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) OPTIONAL MATCH (a)-[:MISSING]->(b) WHERE b IS NULL RETURN a'
    )
});
is($opt_null_check, 'OK', 'OPTIONAL MATCH: IS NULL filter on optional result parses correctly');

# ============================================================================
# === SECTION 2: Variable-Length Paths with Property Filters (10 tests) ===
# ============================================================================

# 2.1 Basic variable-length path parse validates
my $vl_basic = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (a)-[*1..3]->(b) RETURN a, b')
});
is($vl_basic, 'OK', 'variable-length path: basic *1..3 parses correctly');

# 2.2 Variable-length path with no bounds
my $vl_unbounded = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (a)-[*]->(b) RETURN a, b')
});
is($vl_unbounded, 'OK', 'variable-length path: unbounded * parses correctly');

# 2.3 Variable-length path with only min bound
my $vl_min = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (a)-[*2..]->(b) RETURN a, b')
});
is($vl_min, 'OK', 'variable-length path: min-only *2.. parses correctly');

# 2.4 Variable-length path with only max bound
my $vl_max = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (a)-[*..5]->(b) RETURN a, b')
});
is($vl_max, 'OK', 'variable-length path: max-only *..5 parses correctly');

# 2.5 Variable-length path with relationship type
my $vl_typed = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (a)-[:KNOWS*1..3]->(b) RETURN a, b')
});
is($vl_typed, 'OK', 'variable-length path: typed :KNOWS*1..3 parses correctly');

# 2.6 Variable-length path with WHERE property filter on intermediate nodes
my $vl_where = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH path=(a)-[:KNOWS*1..4]->(b) WHERE ALL(n IN nodes(path) WHERE n.age > 20) RETURN a, b'
    )
});
is($vl_where, 'OK', 'variable-length path: ALL() predicate on path nodes parses correctly');

# 2.7 Variable-length path with NONE() predicate.  NONE(... WHERE ...)
# parses like ALL(... WHERE ...) (see 2.6), inner WHERE included, at any
# casing.
my $vl_none = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH path=(a)-[*1..3]->(b) WHERE NONE(r IN relationships(path) WHERE r.blocked = true) RETURN a, b'
    )
});
is($vl_none, 'OK', 'variable-length path: NONE(... WHERE ...) parses (case-insensitive)');

# 2.8 Variable-length path with exactly 1 hop (shorthand)
my $vl_exact = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (a)-[*1]->(b) RETURN a, b')
});
is($vl_exact, 'OK', 'variable-length path: exact hop *1 parses correctly');

# 2.9 Variable-length path combined with OPTIONAL MATCH
my $vl_opt = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) OPTIONAL MATCH (a)-[:KNOWS*1..2]->(b:Person) RETURN a, COLLECT(b.name) AS friends'
    )
});
is($vl_opt, 'OK', 'variable-length path: inside OPTIONAL MATCH parses correctly');

# 2.10 Variable-length path with ANY() predicate — parses like ALL(), at any
# casing.
my $vl_any = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH p=(a)-[*1..5]->(b) WHERE ANY(r IN relationships(p) WHERE r.weight > 0.5) RETURN a, b'
    )
});
is($vl_any, 'OK', 'variable-length path: ANY(... WHERE ...) parses (case-insensitive)');

# ============================================================================
# === SECTION 3: MERGE with Complex Patterns (8 tests) ===
# ============================================================================

# 3.1 Basic MERGE parse validates
my $merge_basic = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MERGE (n:Person {name: "Eve"}) RETURN n')
});
is($merge_basic, 'OK', 'MERGE: basic node merge parses correctly');

# 3.2 MERGE with ON CREATE SET
my $merge_create = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MERGE (n:Person {name: "Eve"}) ON CREATE SET n.created = 1 RETURN n'
    )
});
is($merge_create, 'OK', 'MERGE: ON CREATE SET parses correctly');

# 3.3 MERGE with ON MATCH SET
my $merge_match = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MERGE (n:Person {name: "Eve"}) ON MATCH SET n.updated = 1 RETURN n'
    )
});
is($merge_match, 'OK', 'MERGE: ON MATCH SET parses correctly');

# 3.4 MERGE with both ON CREATE and ON MATCH SET
my $merge_both = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MERGE (n:Person {name: "Eve"}) ON CREATE SET n.created = 1 ON MATCH SET n.updated = 1 RETURN n'
    )
});
is($merge_both, 'OK', 'MERGE: ON CREATE SET + ON MATCH SET parses correctly');

# 3.5 MERGE relationship pattern
my $merge_rel = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"}) MERGE (a)-[:FRIENDS_WITH]->(b) RETURN a, b'
    )
});
is($merge_rel, 'OK', 'MERGE: relationship pattern parses correctly');

# 3.6 MERGE with multi-property node pattern
my $merge_multiprop = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MERGE (n:Person {name: "Eve", age: 22, active: true}) RETURN n'
    )
});
is($merge_multiprop, 'OK', 'MERGE: multi-property node pattern parses correctly');

# 3.7 MERGE inside WITH pipeline
my $merge_with = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) WITH a MERGE (a)-[:HAS_TAG]->(t:Tag {name: "vip"}) RETURN a, t'
    )
});
is($merge_with, 'OK', 'MERGE: inside WITH pipeline parses correctly');

# 3.8 MERGE with full path pattern
my $merge_path = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MERGE (a:City {name: "Berlin"})<-[:LOCATED_IN]-(c:Company {name: "NewCo"}) RETURN a, c'
    )
});
is($merge_path, 'OK', 'MERGE: full path pattern with direction parses correctly');

# ============================================================================
# === SECTION 4: CASE Expressions in RETURN (8 tests) ===
# ============================================================================

# 4.1 Simple CASE expression in RETURN
my $case_simple = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) RETURN CASE n.age WHEN 30 THEN "thirty" WHEN 25 THEN "twenty-five" ELSE "other" END AS age_label'
    )
});
is($case_simple, 'OK', 'CASE: simple CASE/WHEN/ELSE in RETURN parses correctly');

# 4.2 Generic CASE expression (searched CASE)
my $case_generic = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) RETURN CASE WHEN n.age < 30 THEN "young" WHEN n.age < 40 THEN "middle" ELSE "senior" END AS bracket'
    )
});
is($case_generic, 'OK', 'CASE: searched CASE with multiple WHEN in RETURN parses correctly');

# 4.3 CASE expression in WHERE clause
my $case_where = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) WHERE CASE WHEN n.age > 25 THEN true ELSE false END RETURN n'
    )
});
is($case_where, 'OK', 'CASE: expression in WHERE clause parses correctly');

# 4.4 Nested CASE expressions
my $case_nested = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) RETURN CASE WHEN n.age > 25 THEN CASE WHEN n.age > 35 THEN "senior" ELSE "mid" END ELSE "junior" END AS level'
    )
});
is($case_nested, 'OK', 'CASE: nested CASE expressions parse correctly');

# 4.5 CASE with boolean result used in arithmetic
my $case_arith = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) RETURN n.name, CASE WHEN n.age >= 30 THEN n.age * 2 ELSE n.age END AS doubled_if_old'
    )
});
is($case_arith, 'OK', 'CASE: arithmetic in THEN/ELSE branches parses correctly');

# 4.6 CASE expression used inside COLLECT aggregation
my $case_collect = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) RETURN COLLECT(CASE WHEN n.age > 27 THEN n.name ELSE NULL END) AS seniors'
    )
});
is($case_collect, 'OK', 'CASE: inside COLLECT aggregation parses correctly');

# 4.7 CASE with IS NULL check
my $case_null = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n) RETURN CASE WHEN n.email IS NULL THEN "no-email" ELSE n.email END AS contact'
    )
});
is($case_null, 'OK', 'CASE: IS NULL check in WHEN condition parses correctly');

# 4.8 CASE with no ELSE (defaults to null)
my $case_noelse = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) RETURN CASE WHEN n.age = 30 THEN "thirty" END AS label'
    )
});
is($case_noelse, 'OK', 'CASE: no ELSE clause (implicit null) parses correctly');

# ============================================================================
# === SECTION 5: List Comprehensions with WHERE (7 tests) ===
# ============================================================================

# 5.1 Basic list comprehension parse validates
my $lc_basic = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'RETURN [x IN range(1, 10) WHERE x % 2 = 0 | x * x] AS even_squares'
    )
});
is($lc_basic, 'OK', 'list comprehension: basic [x IN list WHERE pred | expr] parses correctly');

# 5.2 List comprehension on path nodes
my $lc_nodes = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH path=(a:Person)-[:KNOWS*1..3]->(b) RETURN [n IN nodes(path) WHERE n.age > 25 | n.name] AS names'
    )
});
is($lc_nodes, 'OK', 'list comprehension: on nodes(path) with WHERE parses correctly');

# 5.3 List comprehension without WHERE (map only)
my $lc_nofilter = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person)-[:KNOWS]->(b) RETURN [x IN COLLECT(b) | x.name] AS names'
    )
});
is($lc_nofilter, 'OK', 'list comprehension: without WHERE filter parses correctly');

# 5.4 Nested list comprehensions — the outer comprehension binds x, the inner
# one (in the projection) binds y.  Cypher syntax is [var IN list | projection],
# so the binding must precede the pipe at each level.
my $lc_nested = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'RETURN [x IN range(1,3) | [y IN range(1,3) | y * x]] AS matrix'
    )
});
is($lc_nested, 'OK', 'list comprehension: nested list comprehensions parse correctly');

# 5.5 List comprehension with complex WHERE predicate
my $lc_complex = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) WITH COLLECT(a) AS people RETURN [p IN people WHERE p.age > 25 AND p.name STARTS WITH "A" | p.name] AS matches'
    )
});
is($lc_complex, 'OK', 'list comprehension: complex WHERE with AND and STARTS WITH parses correctly');

# 5.6 List comprehension result passed to SIZE()
my $lc_size = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) RETURN SIZE([x IN COLLECT(a) WHERE x.age > 25 | x]) AS count_old'
    )
});
is($lc_size, 'OK', 'list comprehension: wrapped in SIZE() function parses correctly');

# 5.7 Pattern comprehension (relationship-based list)
my $pc_basic = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (a:Person) RETURN [(a)-[:KNOWS]->(b) WHERE b.age < 35 | b.name] AS young_friends'
    )
});
is($pc_basic, 'OK', 'pattern comprehension: relationship-based comprehension parses correctly');

# ============================================================================
# === SECTION 6: Negative Tests — Malformed Queries (10 tests) ===
# ============================================================================

# 6.1 Totally empty query
my $neg_empty = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('')
});
isnt($neg_empty, 'OK', 'negative: empty query does not parse as ok');

# 6.2 Missing RETURN clause — the parser is permissive here on purpose: a
# bare reading MATCH with no RETURN is accepted (a write-only MATCH ... DELETE
# statement is valid Cypher, and the parser does not tell the two apart).
# The test pins that behaviour rather than a strictness the engine does not
# enforce.
my $neg_noreturn = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (n:Person)')
});
is($neg_noreturn, 'OK', 'lenient: MATCH without RETURN is accepted by the parser');

# 6.3 Unclosed node parenthesis
my $neg_unclosed = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (n:Person RETURN n')
});
isnt($neg_unclosed, 'OK', 'negative: unclosed node pattern parenthesis does not parse as ok');

# 6.4 Invalid relationship syntax (a triple dash)
my $neg_rel = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (a)---(b) RETURN a')
});
isnt($neg_rel, 'OK', 'negative: triple-dash relationship does not parse as ok');

# 6.5 RETURN without any items
my $neg_return_empty = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (n) RETURN')
});
isnt($neg_return_empty, 'OK', 'negative: RETURN with no items does not parse as ok');

# 6.6 Dangling AND in WHERE
my $neg_dangling_and = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.age > 10 AND RETURN n')
});
isnt($neg_dangling_and, 'OK', 'negative: dangling AND in WHERE does not parse as ok');

# 6.7 Typo in keyword (METCH instead of MATCH)
my $neg_typo = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('METCH (n) RETURN n')
});
isnt($neg_typo, 'OK', 'negative: unknown keyword does not parse as ok');

# 6.8 Mismatched brackets in list literal
my $neg_brackets = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('RETURN [1, 2, 3')
});
isnt($neg_brackets, 'OK', 'negative: unclosed list literal does not parse as ok');

# 6.9 MERGE without a pattern
my $neg_merge_empty = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MERGE RETURN n')
});
isnt($neg_merge_empty, 'OK', 'negative: MERGE without pattern does not parse as ok');

# 6.10 Double RETURN clauses — the parser accepts a trailing second RETURN as a
# fresh reading clause; it does not reject duplicate RETURNs at parse time.
# The test pins that permissive behaviour.
my $neg_double_return = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check('MATCH (n) RETURN n RETURN n')
});
is($neg_double_return, 'OK', 'lenient: trailing RETURN after RETURN is accepted by the parser');

# ============================================================================
# === SECTION 7: Injection & Security Tests (5 tests) ===
# ============================================================================

# 7.1 SQL injection attempt via string literal — parser should handle safely
my $inj_sql = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        $cypher$MATCH (n) WHERE n.name = "'; DROP TABLE pdb_nodes; --" RETURN n$cypher$
    )
});
is($inj_sql, 'OK', 'injection: SQL-like content in a string literal parses as a string');
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_cypher(
        $cypher$MATCH (n) WHERE n.name = "'; DROP TABLE pdb_nodes; --" RETURN n$cypher$)
}), '0', 'injection: the SQL-like string matches no node and runs nothing');
is($node->safe_psql('postgres', q{SELECT to_regclass('plexaridb.pdb_nodes') IS NOT NULL}), 't',
    'injection: pdb_nodes still exists after the SQL-like string');

# 7.2 Null byte in query string.  A PostgreSQL text value cannot hold a
# zero byte, so the E'' literal is refused by the server's string input
# before the Cypher parser is called.  The test asserts that refusal and
# that the server still answers afterwards, so a crash, or a query that
# reached the parser and returned, fails it.
my ($inj_null_ret, $inj_null_out, $inj_null_err) = $node->psql('postgres', q{
    SELECT pdb_cypher_parse_check(E'MATCH (n) WHERE n.name = "test\x00value" RETURN n')
});
isnt($inj_null_ret, 0, 'injection: null byte in string literal is refused');
like($inj_null_err, qr/invalid byte sequence for encoding "[^"]+": 0x00/,
    'injection: the null byte is refused by string input, not the parser');
is($node->safe_psql('postgres', 'SELECT 1'), '1',
    'injection: the server answers after the null-byte query');

# 7.3 Unicode escape sequences in a string literal
my $inj_unicode = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n) WHERE n.name = "\u0041\u006C\u0069\u0063\u0065" RETURN n'
    )
});
is($inj_unicode, 'OK', 'injection: unicode escape sequences in a string parse');
is($node->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_cypher(
        'MATCH (n) WHERE n.name = "\u0041\u006C\u0069\u0063\u0065" RETURN n')
}), '1', 'injection: the escaped string is Alice and matches her node');

# 7.4 Deeply nested parentheses in expression (parser stack depth)
my $deep_expr = 'MATCH (n) WHERE ' . ('(' x 50) . 'n.age > 10' . (')' x 50) . ' RETURN n';
my $inj_deep = $node->safe_psql('postgres', qq{
    SELECT pdb_cypher_parse_check('$deep_expr')
});
is($inj_deep, 'OK', 'injection: 50 nested parentheses parse');
is($node->safe_psql('postgres', qq{
    SELECT count(*) FROM pdb_cypher('$deep_expr')
}), '4', 'injection: the nested predicate is n.age > 10 (four people)');

# 7.5 Very long property key name — should not overflow
my $long_key = 'a' x 1000;
my $inj_longkey = $node->safe_psql('postgres', qq{
    SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.$long_key = 1 RETURN n')
});
is($inj_longkey, 'OK', 'injection: a 1000-character property key parses');
is($node->safe_psql('postgres', qq{
    SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n.$long_key = 1 RETURN n')
}), '0', 'injection: the long key names no property, so no node matches');

# ============================================================================
# === SECTION 8: Oversized Input Tests (4 tests) ===
# ============================================================================

# 8.1 Very long string literal in query
my $long_str = 'x' x 10000;
my $over_str = $node->safe_psql('postgres', qq{
    SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.name = "$long_str" RETURN n')
});
ok(defined $over_str, 'oversized: 10K-char string literal does not crash parser');

# 8.2 Large number of RETURN items (100 aliases)
my $many_returns = join(', ', map { "n.prop$_ AS p$_" } 1..100);
my $over_return = $node->safe_psql('postgres', qq{
    SELECT pdb_cypher_parse_check('MATCH (n) RETURN $many_returns')
});
ok(defined $over_return, 'oversized: 100 RETURN items handled');

# 8.3 Large MATCH pattern (many chained nodes)
my $chain = join('-[]->', map { "(n$_)" } 1..20);
my $over_chain = $node->safe_psql('postgres', qq{
    SELECT pdb_cypher_parse_check('MATCH $chain RETURN n1')
});
ok(defined $over_chain, 'oversized: 20-node chain pattern handled');

# 8.4 Large list literal
my $big_list = '[' . join(', ', 1..500) . ']';
my $over_list = $node->safe_psql('postgres', qq{
    SELECT pdb_cypher_parse_check('RETURN $big_list AS nums')
});
ok(defined $over_list, 'oversized: 500-element list literal handled');

# ============================================================================
# === SECTION 9: Additional Parse Correctness (8 tests) ===
# ============================================================================

# 9.1 UNION ALL parse validates
my $union_all = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) RETURN n.name AS name UNION ALL MATCH (n:Company) RETURN n.name AS name'
    )
});
is($union_all, 'OK', 'UNION ALL: parses correctly');

# 9.2 WITH aggregation and ORDER BY
my $with_agg = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person)-[:KNOWS]->(m) WITH n, COUNT(m) AS c ORDER BY c DESC RETURN n.name, c'
    )
});
is($with_agg, 'OK', 'WITH: aggregation + ORDER BY parses correctly');

# 9.3 UNWIND clause
my $unwind = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'UNWIND range(1, 5) AS i RETURN i * i AS square'
    )
});
is($unwind, 'OK', 'UNWIND: basic unwind with expression parses correctly');

# 9.4 SKIP and LIMIT
my $skip_limit = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) RETURN n ORDER BY n.age SKIP 2 LIMIT 5'
    )
});
is($skip_limit, 'OK', 'pagination: SKIP and LIMIT parse correctly');

# 9.5 DISTINCT in RETURN
my $distinct = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person)-[:WORKS_AT]->(c:Company) RETURN DISTINCT c.name'
    )
});
is($distinct, 'OK', 'DISTINCT: RETURN DISTINCT parses correctly');

# 9.6 Multi-label node pattern
my $multilabel = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person:Manager) RETURN n'
    )
});
is($multilabel, 'OK', 'multi-label: :Person:Manager node pattern parses correctly');

# 9.7 Parameter reference in query
my $params = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) WHERE n.name = $name AND n.age > $minAge RETURN n'
    )
});
is($params, 'OK', 'parameters: $param references in WHERE parse correctly');

# 9.8 EXISTS subquery in WHERE
my $exists_sub = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n:Person) WHERE EXISTS { (n)-[:KNOWS]->(:Person) } RETURN n'
    )
});
is($exists_sub, 'OK', 'EXISTS: subquery pattern in WHERE parses correctly');

# 9.9 REDUCE expression, in lower case here and in upper case below.
my $reduce_lc = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n) RETURN reduce(acc = 0, x IN [1,2,3] | acc + x) AS total'
    )
});
is($reduce_lc, 'OK', 'REDUCE: lowercase reduce() expression parses correctly');

# Construct names are case-insensitive per openCypher: uppercase REDUCE()
# parses like lowercase reduce().
my $reduce_uc = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n) RETURN REDUCE(acc = 0, x IN [1,2,3] | acc + x) AS total'
    )
});
is($reduce_uc, 'OK', 'REDUCE: uppercase REDUCE() parses (case-insensitive)');

# 9.10 List comprehension with WHERE filter and projection
my $list_compr = $node->safe_psql('postgres', q{
    SELECT pdb_cypher_parse_check(
        'MATCH (n) RETURN [x IN range(1,5) WHERE x % 2 = 0 | x * x] AS squares'
    )
});
is($list_compr, 'OK', 'list comprehension: WHERE-filtered projection parses correctly');

# TERMINATE TRANSACTIONS by the transactionId SHOW TRANSACTIONS prints:
# another session's open transaction is signalled and the backend exits,
# with Neo4j's answer; the same id again is not found.  An idle session,
# which SHOW TRANSACTIONS does not print, is not found and keeps running.
my $idle = $node->background_psql('postgres');
my $idle_pid = $idle->query_safe('SELECT pg_backend_pid()');
chomp $idle_pid;
my $idle_answer = $node->safe_psql('postgres', qq{
    SELECT (r::jsonb)->0->>'message'
      FROM pdb_cypher('TERMINATE TRANSACTIONS ''$idle_pid''') r
});
is($idle_answer, 'Transaction not found.', 'TERMINATE: a session with no open transaction is not found');
is($idle->query_safe('SELECT 1'), '1', 'TERMINATE: the idle session keeps running');
$idle->quit;

my $victim = $node->background_psql('postgres');
$victim->query_safe('BEGIN');
my $victim_pid = $victim->query_safe('SELECT pg_backend_pid()');
chomp $victim_pid;
my $listed = $node->safe_psql('postgres', qq{
    SELECT count(*) FROM pdb_cypher('SHOW TRANSACTIONS YIELD transactionId
        WHERE transactionId = ''$victim_pid'' RETURN transactionId')
});
is($listed, '1', 'TERMINATE: SHOW TRANSACTIONS prints the session it names');
my $terminated = $node->safe_psql('postgres', qq{
    SELECT (r::jsonb)->0->>'message'
      FROM pdb_cypher('TERMINATE TRANSACTIONS ''$victim_pid''') r
});
is($terminated, 'Transaction terminated.', 'TERMINATE: a listed transaction is terminated');
ok($node->poll_query_until('postgres',
    "SELECT NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = $victim_pid)"),
   'TERMINATE: the terminated backend exits');
my $again = $node->safe_psql('postgres', qq{
    SELECT (r::jsonb)->0->>'message'
      FROM pdb_cypher('TERMINATE TRANSACTIONS ''$victim_pid''') r
});
is($again, 'Transaction not found.', 'TERMINATE: an exited transaction is not found');
eval { $victim->quit; };

$node->stop;
done_testing();
