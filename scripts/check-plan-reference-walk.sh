#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-plan-reference-walk.sh -- every Cypher plan node kind is either a
# case in plan_references_var_above (cypher_planner.c; the cases are in
# plan_references_var_above_walk, which it and plan_references_var_above_excl
# call) or listed below as reading no row variable, with the reason.
#
# The reference walk answers "does anything above this node read the
# variable?" for dead-variable pruning, and through the props walk's
# default for column pruning.  A node kind it has no case for is treated
# as reading nothing, so a variable read only there is pruned: a FOREACH
# over keys(r), a procedure's argument or an UNWIND would then see a bare
# relationship (no rows, nothing created).  A new node kind fails this
# check until it is classified.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

plan_h=src/query/cypher/cypher_plan.h
planner=src/query/cypher/cypher_planner.c

# Node kinds that carry no expression over row variables.
reads_nothing="
CYP_PLAN_ANALYZE_GRAPH       admin statement, no expression
CYP_PLAN_CREATE_CONSTRAINT   DDL, names only
CYP_PLAN_CREATE_DATABASE     admin statement, names only
CYP_PLAN_CREATE_INDEX        DDL, names only
CYP_PLAN_CREATE_PROCEDURE    DDL, a declaration
CYP_PLAN_DISTINCT            compares the rows its child projected
CYP_PLAN_DROP_CONSTRAINT     DDL, names only
CYP_PLAN_DROP_DATABASE       admin statement, names only
CYP_PLAN_DROP_INDEX          DDL, names only
CYP_PLAN_DROP_PROCEDURE      DDL, names only
CYP_PLAN_EMPTY               produces no rows
CYP_PLAN_FOREACH_INPUT       the FOREACH feed row, read by its parent
CYP_PLAN_LIMIT               Cypher forbids variables in LIMIT
CYP_PLAN_NODE_BY_ID          never planned
CYP_PLAN_SCAN_ALL_NODES      never planned
CYP_PLAN_SHOW_CONSTRAINTS    admin listing, no expression
CYP_PLAN_SHOW_DATABASES      admin listing, no expression
CYP_PLAN_SHOW_FUNCTIONS      admin listing, no expression
CYP_PLAN_SHOW_INDEXES        admin listing, no expression
CYP_PLAN_SHOW_PROCEDURES     admin listing, no expression
CYP_PLAN_SHOW_SETTINGS       admin listing, no expression
CYP_PLAN_SHOW_TRANSACTIONS   admin listing, no expression
CYP_PLAN_SKIP                Cypher forbids variables in SKIP
CYP_PLAN_TERMINATE_TRANSACTIONS  admin statement, literal ids
CYP_PLAN_USE_GRAPH           a graph name
"

kinds=$(awk '/^typedef enum CypherPlanTag/ {e=1} e && /^}/ {exit} e' "$plan_h" \
        | sed 's#/\*.*##' | grep -oE 'CYP_PLAN_[A-Z_]+' | sort -u)
walk=$(awk '/^plan_references_var_above_walk\(/ {w=1} w {print} w && /^}/ {exit}' "$planner" \
       | grep -oE 'case CYP_PLAN_[A-Z_]+' | sed 's/case //' | sort -u)
listed=$(printf '%s\n' "$reads_nothing" | awk 'NF {print $1}' | sort -u)

if [ -z "$kinds" ] || [ -z "$walk" ]; then
    echo "check-plan-reference-walk: could not read the plan node kinds or the walk"
    exit 1
fi

fail=0
for k in $kinds; do
    if ! printf '%s\n' "$walk" | grep -qx "$k" && ! printf '%s\n' "$listed" | grep -qx "$k"; then
        echo "  $k: no case in plan_references_var_above, not listed as reading nothing"
        fail=1
    fi
done
for k in $listed; do
    if printf '%s\n' "$walk" | grep -qx "$k"; then
        echo "  $k: listed as reading nothing but the walk has a case for it"
        fail=1
    fi
    if ! printf '%s\n' "$kinds" | grep -qx "$k"; then
        echo "  $k: listed but no longer a plan node kind"
        fail=1
    fi
done
if [ $fail -ne 0 ]; then
    echo "check-plan-reference-walk: give the node kind a case in"
    echo "  plan_references_var_above for every expression or inner plan it"
    echo "  evaluates, or list it here with the reason it reads no variable."
    exit 1
fi
# Every plan a node holds besides its children -- MERGE's ON CREATE and ON
# MATCH sets, FOREACH's updates, a subquery's body, WHEN's branches -- is
# read by both walks: plan_references_var_above in its node kind's case,
# and plan_references_var_props_above in its case or through the default
# (which asks the reference walk).  A field neither walks reads nothing to
# them: a value only an ON CREATE SET reads would be pruned, and the SET
# would write null.  A new plan-holding field fails here until it is
# walked, or listed below (Struct.field and the reason) as reading no
# variable.
walk_exempt="
"
python3 - "$plan_h" "$planner" "$walk_exempt" <<'PY'
import glob, os, re, sys

plan_h, planner, exempt_text = sys.argv[1:4]
exempt = {l.split()[0] for l in exempt_text.splitlines() if l.strip()}


def strip(t):
    return re.sub(r"/\*.*?\*/", "", t, flags=re.S)


header = strip(open(plan_h).read())
fields = {}
for m in re.finditer(r"typedef\s+struct\s+(\w+)\s*\{(.*?)\}\s*(\w+)\s*;", header, re.S):
    if not re.search(r"CypherPlanNode\s+base\s*;", m.group(2)):
        continue
    held = [f for f in re.findall(r"(?:struct\s+)?CypherPlanNode\s*\*+\s*(\w+)\s*;", m.group(2))
            if f != "base"]
    if held:
        fields[m.group(3)] = held

tags = {}
for src in glob.glob(os.path.join(os.path.dirname(planner), "*.c")):
    text = strip(open(src).read())
    for s, t in re.findall(r"MAKE_PLAN\(\s*(\w+)\s*,\s*(CYP_PLAN_\w+)\s*\)", text):
        tags.setdefault(s, set()).add(t)
    # built by hand: palloc0(sizeof(S)) and then its base.tag
    for s, t in re.findall(r"palloc0?\(\s*sizeof\(\s*(\w+)\s*\)\s*\)\s*;\s*\w+->base\.tag\s*=\s*(CYP_PLAN_\w+)", text):
        tags.setdefault(s, set()).add(t)

code = strip(open(planner).read())


def arms(fn):
    """The walk's top-level switch arms, by node kind ("default" too)."""
    m = re.search(r"^" + fn + r"\(", code, re.M)
    if not m:
        return None
    i = code.find("{", m.end())
    depth = 0
    for j in range(i, len(code)):
        depth += {"{": 1, "}": -1}.get(code[j], 0)
        if depth == 0:
            break
    out, labels, body = {}, [], []
    for line in code[i:j].splitlines():
        lm = re.match(r"^        (case (CYP_PLAN_\w+)|default)\s*:", line)
        if lm:
            if body:
                for t in labels:
                    out[t] = "\n".join(body)
                labels, body = [], []
            labels.append(lm.group(2) or "default")
        elif labels:
            body.append(line)
    for t in labels:
        out[t] = "\n".join(body)
    return out


# The cases live in the _walk functions; the other names are their entries.
ref = arms("plan_references_var_above_walk")
props = arms("plan_references_var_props_above_walk")
bad = []
if ref is None or props is None:
    bad.append("could not read the two walks")
else:
    delegates = "plan_references_var_above(node" in props.get("default", "")
    for struct, held in sorted(fields.items()):
        if not tags.get(struct):
            bad.append(f"{struct}: holds plans but no MAKE_PLAN names its node kind")
        for t in sorted(tags.get(struct, ())):
            for f in held:
                key = f"{struct}.{f}"
                if key in exempt:
                    continue
                if not re.search(r"(->|\.)" + f + r"\b", ref.get(t, "")):
                    bad.append(f"{key}: plan_references_var_above's case {t} does not walk it")
                if t in props:
                    arm = props[t]
                    if not (re.search(r"(->|\.)" + f + r"\b", arm)
                            or "plan_references_var_above(node" in arm):
                        bad.append(f"{key}: plan_references_var_props_above's case {t} does not walk it")
                elif not delegates:
                    bad.append(f"{key}: plan_references_var_props_above has no case {t}, "
                               "and its default does not ask the reference walk")
    for key in sorted(exempt):
        s, _, f = key.partition(".")
        if f not in fields.get(s, []):
            bad.append(f"{key}: listed as exempt but no longer a plan-holding field")
if bad:
    print("check-plan-reference-walk: a plan a node holds is not walked:")
    for b in bad:
        print("  " + b)
    print("  Walk it in both reference walks (its node kind's case), or list it")
    print("  in walk_exempt with the reason no variable is read through it.")
    sys.exit(1)
PY
[ $? -eq 0 ] || exit 1
echo "PASS check-plan-reference-walk"
