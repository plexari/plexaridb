#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-trail-clause.sh — relationship uniqueness is enforced within one
# MATCH clause, never across clauses.
#
# THE CLASS
#
# Cypher keeps a relationship unique within one MATCH clause; a later
# MATCH or OPTIONAL MATCH may bind an edge an earlier clause bound.  A
# chain of Expands does not mark the clause boundary by its shape: a
# clause that continues from a bound variable chains its Expands directly
# onto the earlier clause's.  A uniqueness check applied to every hop of
# the chain -- the trail walk of the plan's own operators, the chain SQL's
# pairwise `e1.edge_id != e2.edge_id`, or the store walk's edge check --
# drops a row that uses one relationship (a self-loop, say) once in each
# of two clauses.  So each hop records its clause (pattern_seq) and the
# checks compare only hops of one clause.
#
# WHAT IT FLAGS
#
# In src/query/cypher/*.c, a string literal writing an edge-id inequality
# (`.edge_id != e` / `.edge_id <> e`) whose emitting statement is not
# guarded, on that line or the three before it, by chain_hops_one_clause() --
# unless its function is listed below as building one pattern of one
# clause (a subquery's own pattern SQL).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

INEQ = re.compile(r'"[^"]*\.edge_id\s*(!=|<>)\s*e%d')
FUNC = re.compile(r"^([a-z_][a-z0-9_]*)\(")
# file:function -> why every hop it compares is in one clause
ONE_PATTERN = {
    "cypher_expr.c:subq_evaluate":
        "an EXISTS/COUNT subquery's own pattern: one clause",
}
bad = []
for path in sorted(glob.glob("src/query/cypher/*.c")):
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    fn = "?"
    for i, line in enumerate(lines):
        m = FUNC.match(line)
        if m:
            fn = m.group(1)
        if INEQ.search(line.split("//", 1)[0]):
            if f"{path.rsplit('/', 1)[-1]}:{fn}" in ONE_PATTERN:
                continue
            window = "\n".join(lines[max(0, i - 3):i + 1])
            if "chain_hops_one_clause(" not in window:
                bad.append(f"{path}:{i + 1}: {line.strip()[:100]}")
if bad:
    print("check-trail-clause: an edge inequality written without "
          "chain_hops_one_clause (uniqueness holds within one MATCH "
          "clause only):")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-trail-clause: OK -- every chain edge inequality is "
      "clause-scoped")
PY
