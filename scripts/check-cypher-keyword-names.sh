#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-cypher-keyword-names.sh -- every word the Cypher lexer reserves is
# tested as a name.
#
# A reserved word is a name where Neo4j reads one (an alias, a node or
# relationship variable, a label, a type, a map key, a property, a
# parameter).  The parser gives every keyword token that reading
# generically, and test/sql/plexaridb_cypher_parse.sql runs each word of
# its list through each position.  A word added to the lexer's table but
# not to that list would be reserved untested, and a statement using it
# as a name (`RETURN 1 AS ends`) could be refused unnoticed.  This check
# holds the list to the table, both ways.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

LEXER = "src/query/cypher/cypher_lexer.c"
TEST = "test/sql/plexaridb_cypher_parse.sql"
lex = open(LEXER, encoding="utf-8").read()
m = re.search(r"static const KeywordEntry keywords\[\]\s*=\s*\{(.*?)\n\};", lex, re.S)
if not m:
    print(f"check-cypher-keyword-names: FAIL -- no keyword table in {LEXER}")
    sys.exit(1)
table = set(re.findall(r'\{\s*"([^"]+)"\s*,\s*CYP_TOK_\w+\s*\}', m.group(1)))
t = open(TEST, encoding="utf-8").read()
m = re.search(r"-- keyword names: begin\n(.*?)-- keyword names: end", t, re.S)
if not m:
    print(f"check-cypher-keyword-names: FAIL -- no '-- keyword names: begin/end' list in {TEST}")
    sys.exit(1)
listed = set(re.findall(r"\('([^']+)'\)", m.group(1)))
bad = []
for k in sorted(table - listed):
    bad.append(f"{LEXER}: keyword '{k}' is reserved but not tested as a name in {TEST}")
for k in sorted(listed - table):
    bad.append(f"{TEST}: '{k}' is listed but the lexer does not reserve it")
if bad:
    print("check-cypher-keyword-names: FAIL -- the keyword-names test does not cover the lexer's table:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-cypher-keyword-names: OK ({len(table)} reserved words, each tested as a name)")
PY
