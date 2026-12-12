#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-window-carry.sh -- the window values a Sort computes reach the
# projection that reads them, through every node a WITH or RETURN can put
# between them.
#
# THE CLASS
#
# row_number(), rank() and dense_rank() read values exec_sort stores on its
# result set.  A Skip, Limit, Filter or Distinct between the Sort and the
# projection that builds a new result set without them makes every row
# answer null: `WITH a ORDER BY a.x DESC LIMIT 3 RETURN row_number()`.
#
# WHAT IT CHECKS (src/query/cypher/cypher_exec.c)
#
#   1. exec_skip, exec_limit, exec_filter and exec_distinct return a new
#      result set only through rs_carry_window (an early empty one aside).
#   2. rs_carry_window renumbers the kept rows (row_number k + 1) and keeps
#      a tie's rank (from the Sort's dense ranks).
#   3. exec_project hands its input's window values to its output.
#
# The regress test plexaridb_window_functions holds the behaviour (every
# window function over each WITH top, against SQL).  Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

EXEC="${1:-src/query/cypher/cypher_exec.c}"

python3 - "$EXEC" <<'PY'
import re, sys

EX = sys.argv[1]
raw = open(EX, encoding="utf-8").read()
code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)
bad = []

def body(name):
    m = re.search(r"^" + re.escape(name) + r"\(", code, re.M)
    if not m:
        return ""
    i = code.index("{", m.end())
    depth = 0
    for j in range(i, len(code)):
        if code[j] == "{":
            depth += 1
        elif code[j] == "}":
            depth -= 1
            if depth == 0:
                return code[i:j + 1]
    return ""

for f in ("exec_skip", "exec_limit", "exec_filter", "exec_distinct"):
    b = body(f)
    if not b:
        bad.append(f"{EX}: {f} not found")
        continue
    if "rs_carry_window(rs, child_rs)" not in b:
        bad.append(f"{EX}: {f} returns its rows without rs_carry_window -- a window function above it answers null")
    # every 'return rs;' must be the early empty result (built just above it)
    for m in re.finditer(r"\breturn rs;", b):
        before = b[max(0, m.start() - 160):m.start()]
        if "cypher_rs_init(rs);" not in before:
            bad.append(f"{EX}: {f} has a 'return rs;' that drops the window values")

cw = body("rs_carry_window")
for pat, what in [(r"window_row_numbers\[k\]\s*=\s*k \+ 1", "renumbers the kept rows"),
                  (r"tied", "keeps a tie's rank")]:
    if not re.search(pat, cw):
        bad.append(f"{EX}: rs_carry_window no longer {what}")

pj = body("exec_project")
if not re.search(r"if \(child_rs->has_window_values\)", pj) or "rs->has_window_values = true" not in pj:
    bad.append(f"{EX}: exec_project no longer hands its input's window values on")

if bad:
    print("check-window-carry: window values can be lost between a Sort and its projection:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-window-carry: every node between a Sort and its projection carries the window values")
PY
