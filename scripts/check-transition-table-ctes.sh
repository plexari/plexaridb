#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A statement trigger's transition tables must not be read through a plan
# chosen on their size.  A PL/pgSQL trigger plans each query once per
# session and keeps the plan: a Named Tuplestore Scan is costed at the size
# it had the first time the trigger fired in that session (one row after a
# one-row statement), and every later statement, however large, runs that
# plan.  Three rules follow.
#
# 1. A CTE that reads a transition table must say MATERIALIZED.  An
#    inlined CTE over it looks free, and the planner will re-evaluate it
#    once per row of the very same tuplestore.  An inlined DISTINCT over
#    the transition rows of a count-store delete trigger is the example:
#    re-run once per transition row, it makes a bulk DELETE quadratic in
#    its row count (auto_explain shows the repeated scans).  MATERIALIZED
#    states what these queries always meant -- evaluate each once -- and
#    is not a hint the planner may ignore.
#
# 2. A statement that joins an old transition table to its new one
#    (old_rows/new_rows, old_edges/new_edges) must run in a function whose
#    SET clause carries enable_nestloop = off.  At one row a side, the
#    planner nests the join: N^2 comparisons.  It can nest at the right
#    sizes too, when the query is costed for its first rows (an EXISTS, a
#    FOR loop's cursor) and it expects many: an EXISTS over two large
#    transition tables can get a nested loop costed as if it stopped
#    early, match nothing, and compare every pair -- quadratic in the
#    statement's row count.  With nested loops off the planner
#    hashes or merges, and both are bounded by work_mem at any size: a
#    hash join adds batches, and a sort spills.  (A hashed EXCEPT is not
#    the fix: a hashed SetOp has no spill path, so its table grows with
#    the statement.)
#
#    "Joins" means a JOIN, a comma join, or an EXISTS or IN subquery that
#    reads the other table.  A UNION of the two reads each once and is not
#    a join.
#
#    The pin applies to every query the function runs and every function
#    it calls.  Keep such functions to their comparison and to callees that
#    plan no joins of their own (C functions that stage the store's delta
#    and mark the node epoch, and plain INSERT ... SELECTs).  A
#    callee that plans joins is a reviewed change.
#
# 3. A statement that reads a transition table runs no ARRAY(SELECT ...)
#    subquery: in its select list such a subquery is one subplan per
#    transition row (each with its own DISTINCT, when it builds a row's
#    distinct labels), which makes a bulk insert pay per row.  Group the
#    rows by the value the subquery reads first (a statement's rows share
#    a few label arrays), and expand each group once, as the count
#    triggers do.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$ROOT" <<'PY'
import os, re, sys

root = sys.argv[1]
transition = ("old_rows", "new_rows", "old_edges", "new_edges")
pairs = (("old_rows", "new_rows"), ("old_edges", "new_edges"))
# a CTE header: "name AS (" or "name AS MATERIALIZED (" / "AS NOT MATERIALIZED ("
header = re.compile(r'(\w+)\s+AS\s+(MATERIALIZED\s+|NOT\s+MATERIALIZED\s+)?\(', re.I)
# a function: its header up to the body's opening dollar quote, the body,
# and the clauses after it up to the statement's end
func = re.compile(r'CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([\w.]+)\s*\(((?:(?!\bCREATE\b).)*?)'
                  r'AS\s+(\$\w*\$)(.*?)\3([^;]*);', re.I | re.S)
nestloop_off = re.compile(r"SET\s+enable_nestloop\s*(?:=|TO)\s*'?off'?", re.I)
join_shape = re.compile(r'\bJOIN\b|\bEXISTS\s*\(|\bIN\s*\(\s*SELECT\b', re.I)
per_row = re.compile(r'\bARRAY\s*\(\s*SELECT\b', re.I)
reads_transition = re.compile(r'\bFROM\s+(?:%s)\b' % "|".join(transition), re.I)
bad_cte, bad_join, bad_sub = [], [], []


def comma_join(stmt, a, b):
    """FROM a [alias], b [alias] -- either order."""
    t = r'(?:%s|%s)' % (a, b)
    return re.search(r'\bFROM\s+%s(?:\s+(?:AS\s+)?\w+)?\s*,\s*%s\b' % (t, t),
                     stmt, re.I) is not None


for base in ("sql/extension", "sql/modules", "enterprise/sql"):
    d = os.path.join(root, base)
    if not os.path.isdir(d):
        continue
    for dirpath, _, files in os.walk(d):
        for fn in sorted(files):
            if not fn.endswith(".sql") or "versions" in dirpath.split(os.sep):
                continue
            path = os.path.join(dirpath, fn)
            text = open(path, encoding="utf-8", errors="replace").read()
            if not any(t in text for t in transition):
                continue
            rel = os.path.relpath(path, root)
            # rule 1
            for m in header.finditer(text):
                name, kind = m.group(1), (m.group(2) or "").strip().upper()
                # the CTE's body: from the open paren to its match
                i, depth = m.end() - 1, 0
                while i < len(text):
                    if text[i] == '(':
                        depth += 1
                    elif text[i] == ')':
                        depth -= 1
                        if depth == 0:
                            break
                    i += 1
                body = text[m.end():i]
                if not any(re.search(r'\b%s\b' % t, body) for t in transition):
                    continue
                if kind != "MATERIALIZED":
                    line = text.count("\n", 0, m.start()) + 1
                    bad_cte.append((rel, line, name))
            # rule 3
            for f in func.finditer(text):
                fname, body = f.group(1), f.group(4)
                clean = re.sub(r'--[^\n]*', lambda c: ' ' * len(c.group(0)), body)
                pos = 0
                for stmt in clean.split(';'):
                    m = per_row.search(stmt)
                    if m and reads_transition.search(stmt):
                        line = text.count("\n", 0, f.start(4) + pos + m.start()) + 1
                        bad_sub.append((rel, line, fname))
                    pos += len(stmt) + 1
            # rule 2
            for f in func.finditer(text):
                fname, head, body, tail = f.group(1), f.group(2), f.group(4), f.group(5)
                if nestloop_off.search(head) or nestloop_off.search(tail):
                    continue
                body_at = f.start(4)
                # statements, comments blanked (kept the same length so
                # offsets still give line numbers)
                clean = re.sub(r'--[^\n]*', lambda c: ' ' * len(c.group(0)), body)
                pos = 0
                for stmt in clean.split(';'):
                    for a, b in pairs:
                        if (re.search(r'\b%s\b' % a, stmt) and re.search(r'\b%s\b' % b, stmt)
                                and (join_shape.search(stmt) or comma_join(stmt, a, b))):
                            lead = len(stmt) - len(stmt.lstrip())
                            line = text.count("\n", 0, body_at + pos + lead) + 1
                            bad_join.append((rel, line, fname, a, b))
                    pos += len(stmt) + 1

if bad_cte:
    print("check-transition-table-ctes: a CTE over a transition table is not MATERIALIZED.")
    print("      The planner estimates a transition table at one row, so an inlined")
    print("      CTE over it can be re-evaluated once per row of that same table.")
    for path, line, name in bad_cte:
        print("  %s:%d  CTE \"%s\"" % (path, line, name))
    print("Fix: declare it AS MATERIALIZED, or read the table once into a")
    print("     variable if the CTE genuinely must be inlined.")
if bad_join:
    print("check-transition-table-ctes: a statement joins a transition table to its")
    print("      pair in a function without SET enable_nestloop = off.  At one")
    print("      estimated row a side the planner nests the join: N^2 comparisons.")
    for path, line, fname, a, b in bad_join:
        print("  %s:%d  %s joins %s and %s" % (path, line, fname, a, b))
    print("Fix: add SET enable_nestloop = off to the function's SET clause (see")
    print("     this script's header for what else that setting reaches).")
if bad_sub:
    print("check-transition-table-ctes: a statement over a transition table runs an")
    print("      ARRAY(SELECT ...) subquery: one subplan per transition row.")
    for path, line, fname in bad_sub:
        print("  %s:%d  %s" % (path, line, fname))
    print("Fix: group the rows by the value the subquery reads, then expand each")
    print("     group once (the label- and triple-count triggers' shape).")
if bad_cte or bad_join or bad_sub:
    sys.exit(1)
print("check-transition-table-ctes: OK (every CTE over a transition table is MATERIALIZED;"
      " every join between two runs with nested loops off; no per-row ARRAY subquery)")
PY
