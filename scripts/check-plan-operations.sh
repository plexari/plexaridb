#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-plan-operations.sh — plexaridb.allowed_operations classifies
# every plan node and sees every plan a statement executes.
#
# THE CLASS
#
# The allowed_operations check walks a statement's plan and classifies each
# node by its tag.  Whatever the walk does not reach, it does not check: a
# write in an arm of WHEN/ELSE the walk skips would let
# `WHEN true THEN { CREATE ... }` create the node under 'read'.  A tag the
# check does not name (a procedure CALL, index, database and procedure DDL,
# TERMINATE TRANSACTIONS, ANALYZE GRAPH, say) must not pass as a read.  And
# a body planned while its statement runs, such as a COLLECT subquery's,
# executes outside the walked plan unless the code that runs it checks it.
# A new plan tag, a new field holding a plan, or a new place that plans and
# runs a body escapes the check unless the check names it.
#
# WHAT IT FLAGS
#
# - a CYP_PLAN_* tag (cypher_plan.h) without a case in
#   cypher_plan_operation (cypher_planner.c), or that switch with a
#   default (an unnamed tag must fall through to CYP_PLAN_OP_UNCLASSIFIED,
#   which only 'all' allows), or the function not answering that last;
# - a field of a plan struct that holds a plan (CypherPlanNode * or **, a
#   pointer to another plan struct) that plan_first_where (the walk
#   cypher_plan_first_denied and cypher_plan_first_restricted share) does
#   not walk, other than the aliases listed below;
# - cypher_check_allowed_operations not deciding through
#   cypher_plan_first_denied;
# - a function under src/query that plans a body (cypher_plan_query) and
#   executes it (cypher_exec_plan) without calling
#   cypher_check_allowed_operations first.
#
# Exit 0 when clean, 1 with the offending lines otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os, re, sys

PLAN_H = "src/query/cypher/cypher_plan.h"
PLANNER = "src/query/cypher/cypher_planner.c"
EXEC = "src/query/cypher/cypher_exec.c"

# Fields that point at plan nodes the tree already holds (an alias, not a
# sub-plan): the walk reaches them through the tree.
ALIASES = {("CypherLatestTopK", "hop"),
           ("CypherPlanNode", "scope_seal_top")}  # the WITH's own top, in the same tree

def strip(text):
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j])); i = j
        elif text.startswith("//", i):
            j = text.find("\n", i); j = n if j < 0 else j
            out.append(" " * (j - i)); i = j
        elif text[i] in "\"'":
            q = text[i]; j = i + 1
            while j < n and text[j] != q and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(q + " " * max(j - i - 2, 0) + (q if j - i >= 2 else "")); i = j
        else:
            out.append(text[i]); i += 1
    return "".join(out)

def functions(text):
    out = []
    for m in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)\(", text, re.M):
        brace = text.find("{", m.end()); semi = text.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue
        depth = 0
        for j in range(brace, len(text)):
            if text[j] == "{": depth += 1
            elif text[j] == "}":
                depth -= 1
                if depth == 0:
                    out.append((m.group(1), brace, j + 1)); break
    return out

def body(text, name):
    for n, s, e in functions(text):
        if n == name:
            return text[s:e]
    return None

bad = []
plan_h = strip(open(PLAN_H, encoding="utf-8").read())
planner = strip(open(PLANNER, encoding="utf-8").read())
execc = strip(open(EXEC, encoding="utf-8").read())

# 1. Every tag classified, no default.
em = re.search(r"typedef enum CypherPlanTag\s*\{(.*?)\}\s*CypherPlanTag;", plan_h, re.S)
tags = re.findall(r"\b(CYP_PLAN_[A-Z0-9_]+)\b", em.group(1)) if em else []
if not tags:
    bad.append(f"{PLAN_H}: CypherPlanTag not found")
op = body(planner, "cypher_plan_operation")
if op is None:
    bad.append(f"{PLANNER}: cypher_plan_operation not found")
else:
    named = set(re.findall(r"case\s+(CYP_PLAN_[A-Z0-9_]+)\s*:", op))
    for t in tags:
        if t not in named:
            bad.append(f"{PLANNER}: {t} has no case in cypher_plan_operation "
                       f"(classify it as a read or as the operation it needs)")
    if re.search(r"\bdefault\s*:", op):
        bad.append(f"{PLANNER}: cypher_plan_operation's switch has a default; "
                   f"an unnamed tag must answer CYP_PLAN_OP_UNCLASSIFIED")
    if not re.search(r"return\s+CYP_PLAN_OP_UNCLASSIFIED\s*;\s*\}\s*$", op):
        bad.append(f"{PLANNER}: cypher_plan_operation does not end by answering "
                   f"CYP_PLAN_OP_UNCLASSIFIED")

# 2. Every plan-holding field walked.  cypher_plan_first_denied and
# cypher_plan_first_restricted share one walk, plan_first_where; that is
# the function that must reach every field.
# The cases are in the stamped walk; plan_first_where is its entry.
walker = body(planner, "plan_first_where_walk") or ""
if not walker:
    bad.append(f"{PLANNER}: plan_first_where not found")
if "plan_first_where(" not in (body(planner, "cypher_plan_first_denied") or ""):
    bad.append(f"{PLANNER}: cypher_plan_first_denied does not walk through plan_first_where")
if "plan_first_where(" not in (body(planner, "cypher_plan_first_restricted") or ""):
    bad.append(f"{PLANNER}: cypher_plan_first_restricted does not walk through plan_first_where")
for sm in re.finditer(r"(?:typedef\s+)?struct\s+(\w+)\s*\{(.*?)\}\s*(\w*)\s*;", plan_h, re.S):
    sname = sm.group(3) or sm.group(1)
    for fm in re.finditer(r"(?:^|;|\{)\s*(?:const\s+)?(?:struct\s+)?(CypherPlan\w*)\s*(\*+)\s*(\w+)\s*(\[[^\]]*\])?\s*;",
                          sm.group(2), re.M):
        field = fm.group(3)
        if (sname, field) in ALIASES:
            continue
        if field == "child":
            if not re.search(r"walk\s*=\s*walk->child", walker):
                bad.append(f"{PLANNER}: plan_first_where does not walk child")
            continue
        if not re.search(r"(->|\.)\s*" + field + r"\b", walker):
            bad.append(f"{PLAN_H}: {sname}.{field} holds a plan that "
                       f"plan_first_where does not walk")

# 3. The check decides through the walk.
chk = body(execc, "cypher_check_allowed_operations") or ""
if "cypher_plan_first_denied(plan" not in chk:
    bad.append(f"{EXEC}: cypher_check_allowed_operations does not decide "
               f"through cypher_plan_first_denied")

# 4. A body planned and run at execution is checked first.
for root, _, files in os.walk("src/query"):
    for f in files:
        if not f.endswith(".c"):
            continue
        path = os.path.join(root, f)
        text = strip(open(path, encoding="utf-8", errors="replace").read())
        for name, s, e in functions(text):
            b = text[s:e]
            if "cypher_plan_query(" not in b or "cypher_exec_plan(" not in b:
                continue
            for x in re.finditer(r"\bcypher_exec_plan\(", b):
                before = b[:x.start()]
                last_plan = before.rfind("cypher_plan_query(")
                last_check = before.rfind("cypher_check_allowed_operations(")
                if last_plan >= 0 and last_check < last_plan:
                    line = text.count("\n", 0, s + x.start()) + 1
                    bad.append(f"{path}:{line}: {name} executes a body it planned "
                               f"without cypher_check_allowed_operations")

if bad:
    print("check-plan-operations: plexaridb.allowed_operations may miss a write:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-plan-operations: OK ({len(tags)} plan tags classified; every "
      f"plan-holding field walked; runtime bodies checked)")
PY
