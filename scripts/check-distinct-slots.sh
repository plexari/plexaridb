#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-distinct-slots.sh -- a deduplication over a WITH's projection
# compares each item where its value is, not at its position.
#
# THE CLASS
#
# A WITH's Project writes its items at positions [0, item_count) and then
# writes each alias into its variable's slot.  When that slot is another
# item's position the alias write overwrites the positional copy:
#   MATCH (s)-->(m)-->(g) WITH DISTINCT m, g ...
# with m's slot at position 1 leaves (m, m) at the positions, and a
# DISTINCT that compares positions answers fewer rows than
# `WITH DISTINCT g, m`; a swap (`WITH DISTINCT g AS m, m AS g`) goes wrong
# the same way.  A RETURN writes no alias slots, so its positions hold.
#
# WHAT IT CHECKS (src/query/cypher/cypher_exec.c)
#
#   1. exec_distinct compares a WITH's items at their alias slots
#      (project_item_slot for each item, row_hash_slots /
#      rows_equal_slots) at every hash and comparison, and positions only
#      for a final RETURN.
#   2. exec_project writes no alias slot for a final RETURN (it places its
#      items through project_place_items, which returns before the alias
#      slots for one), the premise of comparing a RETURN's positions.
#   3. Every executor function that hashes or compares the rows of a
#      Project it reads (a CypherPlanProject cast, or a call of a helper
#      in PROJECT_HELPERS that reads one, beside a row hash or row
#      equality) is exec_distinct or listed below with why its columns
#      are where it reads them.  A new one fails until it is
#      classified; a listed one that is gone fails too.
#
# Exit 0 when clean, 1 with the findings otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

EXEC="${1:-src/query/cypher/cypher_exec.c}"

python3 - "$EXEC" <<'PY'
import re, sys

EX = sys.argv[1]
raw = open(EX, encoding="utf-8").read()
code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)
bad = []

def close(pos):
    depth = 0
    for j in range(pos, len(code)):
        if code[j] == "{":
            depth += 1
        elif code[j] == "}":
            depth -= 1
            if depth == 0:
                return j
    return None

funcs = {}
for m in re.finditer(r"^([a-z_][a-z_0-9]*)\([^;{]*?\)\s*\{", code, re.M | re.S):
    s = code.index("{", m.start())
    e = close(s)
    if e is not None and m.group(1) not in funcs:
        funcs[m.group(1)] = code[s:e + 1]

# ---- 1. exec_distinct ------------------------------------------------------
d = funcs.get("exec_distinct", "")
for pat, what in [
        (r"!proj->is_final_return", "tells a WITH's Project from a RETURN's"),
        (r"project_item_slot\(\s*proj\s*,\s*j\s*,", "resolves each item's alias slot (project_item_slot)"),
        (r"row_hash_slots\(", "hashes the resolved slots"),
        (r"rows_equal_slots\(", "compares the resolved slots")]:
    if not re.search(pat, d):
        bad.append(f"{EX}: exec_distinct no longer {what}")
# Every positional hash or comparison is the RETURN side of a choice whose
# WITH side reads the resolved slots.
for cols, slots_ in (("row_hash_cols(", "row_hash_slots("), ("rows_equal_cols(", "rows_equal_slots(")):
    if d.count(cols) != d.count(slots_):
        bad.append(f"{EX}: exec_distinct calls {cols[:-1]} {d.count(cols)} times but "
                   f"{slots_[:-1]} {d.count(slots_)} -- a site compares a WITH's positions")

# ---- 2. exec_project's alias writes ----------------------------------------
pj = funcs.get("exec_project", "")
pp = funcs.get("project_place_items", "")
if not re.search(r"project_place_items\(", pj) or \
        not re.search(r"if\s*\(\s*proj->is_final_return\s*\)\s*return\s*;.*?cypher_var_table_lookup", pp, re.S):
    bad.append(f"{EX}: exec_project writes alias slots for a final RETURN, or no longer "
               f"through project_place_items, which returns before them for a RETURN -- a "
               f"RETURN's positions are compared as written")

# ---- 3. every other reader --------------------------------------------------
LISTED = {
    "try_sort_limit_pushdown": "records where its items are read from (project_item_slot) and compares those",
    "exec_union": "dedups the branches' outputs, each a final RETURN, which writes no alias slots",
}
# helpers that read a Project for their caller
PROJECT_HELPERS = {
    "set_op_branch_cols": "a set operation branch's RETURN item count, through what the "
                          "RETURN adds over its Project",
}
READ = re.compile(r"row_hash_cols\(|rows_equal_cols\(|row_hash_slots\(|rows_equal_slots\(|build_row_hash_table_cols\(")
seen = set()
for h in PROJECT_HELPERS:
    if h not in funcs or "CypherPlanProject *)" not in funcs[h]:
        bad.append(f"{EX}: PROJECT_HELPERS lists '{h}', which no longer reads a Project")
for f, b in funcs.items():
    reads_project = ("(CypherPlanProject *)" in b or
                     any(re.search(r"\b" + h + r"\s*\(", b) for h in PROJECT_HELPERS if h != f))
    if not reads_project or not READ.search(b):
        continue
    if f == "exec_distinct":
        continue
    if f in LISTED:
        seen.add(f)
        continue
    bad.append(f"{EX}: {f} hashes or compares the rows of a Project it reads -- compare a "
               f"WITH's items at their alias slots, or list it here with why its columns hold")
for f in LISTED:
    if f not in seen:
        bad.append(f"{EX}: the listed reader '{f}' no longer reads a Project's rows; drop it from the list")

if bad:
    print("check-distinct-slots: a deduplication can read a projection's overwritten positions:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-distinct-slots: every deduplication over a WITH compares its items where they are")
PY
