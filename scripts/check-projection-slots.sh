#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-projection-slots.sh — a projection's items land where they are
# read: a RETURN's in its columns, a WITH's also in its aliases' slots.
#
# THE CLASS
#
# A RETURN's results are read by position: item j is column j.  A WITH's
# items are read by name after it, so it also puts each alias in its
# variable's slot.  The sort+limit pushdown (ORDER BY ... LIMIT answered
# by the scan) projects the rows it fetches itself.  If it puts every item
# in the slot of the variable that shares its alias's name for a RETURN
# too, then RETURN b.i AS b ORDER BY b LIMIT 5 answers whatever sits in
# column 0 (node a's stub) instead of b.i, and DISTINCT and a
# relationship's alias (RETURN r.w AS r) go wrong the same way.
#
# WHAT IT FLAGS
#
#  1. project_place_items no longer writing every item to its column, or
#     writing an alias into its variable's slot for a final RETURN;
#  2. project_item_slot no longer answering a RETURN's column;
#  3. a function of cypher_exec*.c that evaluates a projection's items
#     without placing them through project_place_items;
#  4. a projection alias looked up in the variable table anywhere but the
#     two helpers (an aggregate's own items are another node's);
#  5. exec_distinct or the pushdown's DISTINCT comparing slots other than
#     project_item_slot's;
#  6. the pushdown reached without its switch (plexaridb.sort_limit_pushdown,
#     the fallback the fast-path differential compares it with), or the
#     generator no longer drawing ORDER BY ... LIMIT over shadowing aliases.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(t):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\(([^;{]*?)\)\s*\{", t, re.M):
        depth, i = 0, m.end() - 1
        while i < len(t):
            if t[i] == "{":
                depth += 1
            elif t[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out[m.group(1)] = t[m.end():i]
    return out

EXE = "src/query/cypher/cypher_exec.c"
bad = []
fns = {}
for path in sorted(glob.glob("src/query/cypher/cypher_exec*.c")):
    for name, b in functions(strip(open(path, encoding="utf-8").read())).items():
        fns[name] = (path, b)

def body(name):
    if name not in fns:
        bad.append(f"{EXE}: {name} is gone")
        return ""
    return fns[name][1]

def need(name, pat, what):
    b = body(name)
    if b and not re.search(pat, b, re.S):
        bad.append(f"{fns.get(name, (EXE,))[0]}: {name}: {what}")

HELPERS = {"project_place_items", "project_item_slot"}

# 1, 2. the helpers
need("project_place_items", r"out_row->values\[j\]\s*=\s*vals\[j\].*?"
     r"if\s*\(\s*proj->is_final_return\s*\)\s*return\s*;.*?cypher_var_table_lookup\s*\(\s*ctx->vars\s*,\s*proj->items\[j\]\.alias",
     "every item to its column, and an alias into its variable's slot only after a final RETURN has returned")
need("project_item_slot", r"if\s*\(\s*proj->is_final_return[^)]*\)\s*return\s+j\s*;",
     "a RETURN's item is no longer read from its column")

# 3, 4. one placement
for name, (path, b) in fns.items():
    if name in HELPERS:
        continue
    if re.search(r"cypher_eval_expr\s*\(\s*\w+->items\[\w+\]\.expr->ast_expr", b) and \
            not re.search(r"project_place_items\s*\(", b):
        bad.append(f"{path}: {name} evaluates a projection's items without placing them "
                   f"through project_place_items")
    if re.search(r"cypher_var_table_lookup\s*\([^;]*\b(?!agg_)\w*->items\[\w+\]\.alias", b):
        bad.append(f"{path}: {name} puts a projection alias in its variable's slot itself; "
                   f"that is project_place_items' (a RETURN's alias must not move)")

# 5. DISTINCT reads where the items are
need("exec_distinct", r"project_item_slot\s*\(\s*proj\s*,", "it compares slots other than the items'")
need("try_sort_limit_pushdown", r"dedup_slots\[dedup_nslots\+\+\]\s*=\s*project_item_slot\s*\(",
     "its DISTINCT compares slots other than the items'")

# 6. the switch and the generator
calls = [n for n, (_, b) in fns.items() if re.search(r"\btry_sort_limit_pushdown\s*\(", b) and n != "try_sort_limit_pushdown"]
for n in calls:
    if not re.search(r"plexaridb_sort_limit_pushdown\s*&&[^{]*try_sort_limit_pushdown\s*\(|"
                     r"if\s*\(\s*plexaridb_sort_limit_pushdown\s*&&.*?try_sort_limit_pushdown\s*\(", fns[n][1], re.S):
        bad.append(f"{fns[n][0]}: {n} reaches try_sort_limit_pushdown without plexaridb.sort_limit_pushdown")
if not calls:
    bad.append(f"{EXE}: try_sort_limit_pushdown is no longer called")
g = open("test/fastpath/gen.py", encoding="utf-8").read()
r = open("test/fastpath/fastpath_diff.py", encoding="utf-8").read()
m = re.search(r"def shadow_sort\(self\).*?(?=\n    def )", g, re.S)
if not m or not all(x in m.group(0) for x in ('"b"', '"a_as_b"', '"swap"', '"rel"', "DISTINCT", "WITH", "LIMIT")):
    bad.append("test/fastpath/gen.py: the shadow_sort draw is gone or narrower")
if not re.search(r"qg\.shadow_sort\(\)\s*for\s*_\s*in\s*range\(a\.shadow_reads\)", r):
    bad.append("test/fastpath/fastpath_diff.py: the runner no longer draws shadow_sort")
sw = open("test/fastpath/switches.txt", encoding="utf-8").read()
if not re.search(r"^plexaridb\.sort_limit_pushdown\s+fallback\s+off", sw, re.M):
    bad.append("test/fastpath/switches.txt: plexaridb.sort_limit_pushdown is not a fallback the differential compares")

if bad:
    print("check-projection-slots: a projection's item could land where it is not read:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-projection-slots: OK -- every projection places its items through one helper "
      "(a RETURN's in its columns), DISTINCT reads them there, the pushdown has its switch")
PY
