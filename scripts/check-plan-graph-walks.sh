#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-plan-graph-walks.sh — a walk over the plan reads each node once,
# and the planner can be cancelled.
#
# THE CLASS
#
# An OPTIONAL MATCH's pattern is planned on the same input node the
# Optional takes as its left child (the executor runs it once and lends
# its rows to the pattern), so a plan is a graph, not a tree.  A walk that
# follows child and right_child reads that input once per path: a chain of
# k OPTIONAL MATCHes 2^k times, and a pass that runs such a walk at every
# node 4^k.  Twenty clauses planned for seconds, a hundred never finished,
# and nothing in the planner checked for interrupts, so neither a cancel
# nor statement_timeout ended it.
#
# WHAT IT FLAGS (in cypher_planner.c and cypher_analyze.c, or the tree
# whose root is given as $1)
#
# - a planner function that calls itself on a right child (right_child,
#   or plan_search_right) and neither stamps the nodes it reads
#   (plan_walk_first, for a walk that answers a question) nor visits each
#   once (plan_pass_first_visit, for a pass), unless it is listed below
#   with the reason it cannot reach a node twice -- and a listed one that
#   no longer does so;
# - a call of a pass that visits each node once, from outside its own
#   recursion, not under PLAN_PASS: it would run under the number of the
#   pass that called it and skip the nodes that pass visited;
# - a stamped walk (<name>_walk(..., uint64 gen)) called from outside its
#   own body with any number but a new one (++plan_walk_gen);
# - optimize_dead_variables deciding by one parent rather than all of a
#   node's (plan_parents_of over plan_parents_build);
# - optimize_skip_dst_props asking about more than SKIP_DST_CHAIN_MAX
#   Expands below each one, and lcons in the planner (a list is an array:
#   putting each item in front moves every item already there);
# - a check_stack_depth() in the planner or the analyser not followed by
#   CHECK_FOR_INTERRUPTS();
# - cypher_plan_query not clearing the planner's statics an error in an
#   earlier statement left set (plan_push_floor, plan_pass_gen): with
#   interrupts checked, a cancel can end any planning midway.  The import
#   context it takes before it can raise is check-query-statics.sh's.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

ROOT="${1:-.}"

python3 - "$ROOT" <<'PY'
import re, sys

root = sys.argv[1]
PL = root + "/src/query/cypher/cypher_planner.c"
AN = root + "/src/query/cypher/cypher_analyze.c"
bad = []

def blank(text):
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  text, flags=re.S)

def functions(code):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z_0-9]*)\([^;{]*?\)\s*\{", code, re.M | re.S):
        s = code.index("{", m.start())
        d = 0
        for j in range(s, len(code)):
            if code[j] == "{":
                d += 1
            elif code[j] == "}":
                d -= 1
                if d == 0:
                    break
        out.setdefault(m.group(1), (m.start(), code[s:j + 1]))
    return out

code = blank(open(PL, encoding="utf-8").read())
funcs = functions(code)

# Walks that cannot reach a node twice, and why.
EXEMPT = {
    "find_expand_for_dst_var": "reaches a right child only through plan_search_right, which stops at an Optional",
    "find_expand_for_edge_var": "reaches a right child only through plan_search_right, which stops at an Optional",
    "find_scan_for_var": "reaches a right child only through plan_search_right, which stops at an Optional",
    "find_varexpand_for_dst_var": "reaches a right child only through plan_search_right, which stops at an Optional",
    "find_varexpand_for_edge_var": "reaches a right child only through plan_search_right, which stops at an Optional",
    "find_varexpand_for_path_var": "reaches a right child only through plan_search_right, which stops at an Optional",
    "mark_correlated_anchors": "walks one MATCH's own plan and stops at its input, where an Optional's sharing begins",
    "plan_parents_gather": "returns at a node it has gathered (the hash entry was found)",
}

# ---- walks over a right child ---------------------------------------
used = set()
for name, (pos, b) in funcs.items():
    recurse = re.search(r"\b" + name + r"\([^;]*right_child", b) or \
        re.search(r"\b" + name + r"\(\s*plan_search_right", b)
    if not recurse:
        continue
    if "plan_walk_first(" in b or "plan_pass_first_visit(" in b:
        continue
    if name in EXEMPT:
        used.add(name)
        continue
    bad.append(f"{PL}:{code.count(chr(10), 0, pos) + 1}: {name} follows a right "
               f"child without plan_walk_first or plan_pass_first_visit; an "
               f"OPTIONAL MATCH's input is reached once per path")
for name in EXEMPT:
    if name not in used:
        bad.append(f"{PL}: {name} is listed as a walk that cannot reach a node "
                   f"twice but no longer follows a right child (or is gone); "
                   f"drop it from the list")

# ---- passes run under PLAN_PASS ----------------------------------------
# A pass's own recursion through a helper of its own runs under its number.
OWN_HELPERS = {
    ("estimate_node_rows", "estimate_node"): "estimates a node from its subtree's estimates, inside the estimation pass",
}
passes = [n for n, (_, b) in funcs.items() if "plan_pass_first_visit(" in b
          and n != "plan_pass_first_visit"]
if len(passes) < 8:
    bad.append(f"{PL}: expected the planner's passes to visit each node once "
               f"(plan_pass_first_visit), found {len(passes)}")
for p in passes:
    for name, (pos, b) in funcs.items():
        if name == p or (name, p) in OWN_HELPERS:
            continue
        for m in re.finditer(r"\b" + p + r"\(", b):
            before = b[max(0, m.start() - 10):m.start()]
            if not before.rstrip().endswith("PLAN_PASS("):
                ln = code.count("\n", 0, pos + m.start()) + 1
                bad.append(f"{PL}:{ln}: {name} calls the pass {p} outside "
                           f"PLAN_PASS; it would skip the nodes its caller's "
                           f"pass visited")

# ---- stamped walks start with a new number ------------------------------
walks = [n for n, (_, b) in funcs.items() if n.endswith("_walk") and "plan_walk_first(" in b]
for w in walks:
    for name, (pos, b) in funcs.items():
        if name == w:
            continue
        for m in re.finditer(r"\b" + w + r"\(", b):
            close = b.find(";", m.end())
            if "++plan_walk_gen" not in b[m.end():close]:
                ln = code.count("\n", 0, pos + m.start()) + 1
                bad.append(f"{PL}:{ln}: {name} calls the stamped walk {w} with "
                           f"a number not new (++plan_walk_gen)")

# ---- dead variables decide over every parent -----------------------------
dv = funcs.get("optimize_dead_variables", (0, ""))[1]
if "plan_parents_of(" not in dv or "parent_is_distinct" in dv:
    bad.append(f"{PL}: optimize_dead_variables does not decide over every "
               f"parent of a node (plan_parents_of)")
cq = funcs.get("cypher_plan_query", (0, ""))[1]
if not re.search(r"(\w+) = plan_parents_build\(result\);\s*PLAN_PASS\("
                 r"optimize_dead_variables\(result, result, \1\)\);\s*plan_parents_free\(\1\);", cq):
    bad.append(f"{PL}: cypher_plan_query does not hand optimize_dead_variables "
               f"the plan's parents (plan_parents_build)")

# ---- statics left set by an error ------------------------------------------
for st in ("plan_push_floor = NULL;", "plan_pass_gen = 0;"):
    if st not in cq:
        bad.append(f"{PL}: cypher_plan_query does not clear a static an error "
                   f"may have left set ({st})")

# ---- the chain walks of the property pruning ------------------------------
sd = funcs.get("optimize_skip_dst_props", (0, ""))[1]
if not re.search(r"while \(walk != NULL && asked < SKIP_DST_CHAIN_MAX\)", sd) or \
        not re.search(r"asked\+\+;", sd):
    bad.append(f"{PL}: optimize_skip_dst_props asks about every Expand below "
               f"each one (SKIP_DST_CHAIN_MAX); a chain of n hops costs n^3")
for m in re.finditer(r"\blcons\(", code):
    bad.append(f"{PL}:{code.count(chr(10), 0, m.start()) + 1}: lcons in the "
               f"planner: each call moves every item; append and read from "
               f"the end")

# ---- interrupts ---------------------------------------------------------
for path in (PL, AN):
    text = blank(open(path, encoding="utf-8").read())
    for m in re.finditer(r"check_stack_depth\(\);\n(?![ \t]*CHECK_FOR_INTERRUPTS\(\);)", text):
        bad.append(f"{path}:{text.count(chr(10), 0, m.start()) + 1}: "
                   f"check_stack_depth() without CHECK_FOR_INTERRUPTS() after "
                   f"it; a long plan could not be cancelled")

if bad:
    print("check-plan-graph-walks: a plan walk can read a node more than once, "
          "or the planner cannot be cancelled")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-plan-graph-walks: OK ({len(passes)} passes visit each node once, "
      f"{len(walks)} stamped walks, {len(EXEMPT)} walks listed)")
PY
