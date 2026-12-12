#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-pattern-where-hoisted.sh — a pattern's inline WHERE is applied in
# one place, the parser's hoist into the owning WHERE, and nowhere else.
#
# THE CLASS
#
# A pattern's inline WHERE, (n:L WHERE pred), restricts its node or
# relationship wherever the pattern puts it.  A consumer that reads the
# predicate from the pattern applies it only where that consumer looks:
# a planner that reads it for the node a scan starts from drops it on every
# other node a walk reaches (an end, a middle, a variable-length end, a node
# bound by an earlier clause, one in an OPTIONAL MATCH or a subquery) and
# returns the rows it excludes.
#
# So the parser moves every node's and relationship's inline WHERE into
# the WHERE of the MATCH, EXISTS or COUNT subquery, or pattern
# comprehension owning the pattern (hoist_pattern_wheres), which every
# consumer honours in every position; the analyzer refuses one nothing
# took (CREATE, MERGE, a pattern used as an expression), rather than
# create the node and ignore the predicate.
#
# WHAT IT FLAGS
#
#   - `inline_where` anywhere under src/ but the AST header, the parser,
#     the analyzer and fp_node() in cypher_query.c (the plan-cache key,
#     which keys a leftover the analyzer then refuses)
#   - analyze_node_pattern() or analyze_rel_pattern() that does not refuse
#     a pattern still carrying one (refuse_pattern_predicate)
#
# KNOWN LIMITS: a new construct owning a pattern and a WHERE must call
# hoist_pattern_wheres itself; one that does not is refused at analysis
# (an error, not a dropped predicate), which the regress sweep in
# plexaridb_gql_cypher catches for the forms it lists.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os
import re
import sys

ALLOWED = {
    "src/query/cypher/cypher_ast.h",
    "src/query/cypher/cypher_parser.c",
    "src/query/cypher/cypher_analyze.c",
}
FINGERPRINT = "src/query/cypher/cypher_query.c"
ANALYZER = "src/query/cypher/cypher_analyze.c"
fails = []


def function_body(text, name):
    """The body of the C function defined as `name(` at a line start."""
    m = re.search(r"^%s\(" % re.escape(name), text, re.M)
    if not m:
        return None
    start = text.index("{", m.end())
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return (start, i + 1)
    return None


for root, _, files in os.walk("src"):
    for f in files:
        if not f.endswith((".c", ".h")):
            continue
        path = os.path.join(root, f)
        try:
            text = open(path, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        if "inline_where" not in text or path in ALLOWED:
            continue
        span = function_body(text, "fp_node") if path == FINGERPRINT else None
        lines = set()
        for m in re.finditer(r"inline_where", text):
            if span and span[0] <= m.start() < span[1]:
                continue
            lines.add(text.count("\n", 0, m.start()) + 1)
        for line in sorted(lines):
            fails.append("%s:%d: reads a pattern's inline_where; the parser "
                         "hoists it into the owning WHERE "
                         "(hoist_pattern_wheres)" % (path, line))

text = open(ANALYZER, encoding="utf-8").read()
for fn in ("analyze_node_pattern", "analyze_rel_pattern"):
    span = function_body(text, fn)
    body = text[span[0]:span[1]] if span else ""
    if not re.search(r"inline_where\s*!=\s*NULL", body) or \
            "refuse_pattern_predicate(" not in body:
        fails.append("%s: %s() does not refuse a pattern still carrying an "
                     "inline WHERE (refuse_pattern_predicate)" % (ANALYZER, fn))

if fails:
    print("check-pattern-where-hoisted: FAIL")
    for f in fails:
        print("  " + f)
    sys.exit(1)
print("check-pattern-where-hoisted: ok")
PY
