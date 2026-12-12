#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-subquery-scope.sh -- a subquery expression's body keeps the outer
# scope through its own clauses, and what a FOREACH binds stays inside it.
#
# THE CLASS
#
# A name a clause brings into scope must answer as bound exactly where it
# is in scope.  Two scopes need care:
#   - EXISTS, COUNT and COLLECT bodies import the outer names.  A WITH of
#     the body that dropped them like its own would make `COUNT { WITH 1
#     AS k MATCH (n)-->() }` count every edge in the graph for every n,
#     and `COLLECT { WITH 5 AS k RETURN x + k }` read another item's value
#     in x's slot.  The outer scope is the body's base layer (as in
#     Neo4j); a body clause that binds one of its names again is an error.
#   - A FOREACH's names are not bound after it; if they were,
#     `FOREACH (x IN l | CREATE (n:F)) WITH * MATCH (n:F)` would read a
#     null n.
#
# WHAT IT CHECKS
#
#   1. cypher_analyze.c: EXISTS/COUNT and COLLECT record the names in scope
#      where they stand (record_subquery_scope) and refuse a body clause
#      that binds one again (check_body_shadowing: UNWIND, WITH, RETURN); a
#      body's WITH hides no base-layer name, nor puts one out of its
#      WHERE's reach.
#   2. cypher_expr.c: the body imports only those names, as a base layer,
#      and the feed row carries only them -- one helper each
#      (subq_set_imports, subq_feed_row), used by both evaluators, and the
#      only call that sets an import context.
#   3. cypher_planner.c: the base-layer flag is one-shot and set only by
#      that call (a correlated CALL's imports are ordinary names);
#      with_scope_reset leaves base-layer imports bound; with_scope_seal
#      keeps them and marks the seal (scope_import_base); plan_foreach
#      restores the bound marks it found.
#   4. cypher_exec.c: the seal fills base-layer imports from the feed on the
#      WITH's own Project or Aggregate and on its top, whatever the row
#      holds (scope_fill_imports).
#
# The regress test plexaridb_cypher_var_scope's subquery and FOREACH
# section holds the behaviour, against Neo4j 5.26's answers.  Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

AN="${1:-src/query/cypher/cypher_analyze.c}"
EXPR="${2:-src/query/cypher/cypher_expr.c}"
PL="${3:-src/query/cypher/cypher_planner.c}"
EX="${4:-src/query/cypher/cypher_exec.c}"

python3 - "$AN" "$EXPR" "$PL" "$EX" <<'PY'
import re, sys

AN, EXPR, PL, EX = sys.argv[1:5]
bad = []

def load(path):
    raw = open(path, encoding="utf-8").read()
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  raw, flags=re.S)

def body(code, name):
    # The definition, not a prototype: the first `{` comes before any `;`.
    for m in re.finditer(r"^" + re.escape(name) + r"\(", code, re.M):
        brace = code.find("{", m.end())
        semi = code.find(";", m.end())
        if brace >= 0 and (semi < 0 or brace < semi):
            break
    else:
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

def case_block(code, tag):
    m = re.search(r"case " + tag + r":", code)
    if not m:
        return ""
    end = code.find("\n        case CYP_AST_", m.end())
    return code[m.end():end if end > 0 else len(code)]

an, ex, pl, ec = load(AN), load(EXPR), load(PL), load(EX)

# ---- 1. the analyzer ------------------------------------------------------
rec = body(an, "record_subquery_scope")
if not rec:
    bad.append(f"{AN}: record_subquery_scope not found")
else:
    for pat, what in [
            (r"scope_hidden", "leaves out the names a WITH dropped"),
            (r"expr_locals", "keeps the names local to an enclosing expression"),
            (r"where_hidden", "leaves out what a WITH's WHERE may not read"),
            (r"GetMemoryChunkContext\(expr\)", "records in the node's own memory"),
            (r"\*recorded = true", "records once"),
            (r"check_body_shadowing\(", "checks the body for shadowing")]:
        if not re.search(pat, rec):
            bad.append(f"{AN}: record_subquery_scope no longer {what}")
for tag in ("CYP_AST_COUNT_SUBQUERY", "CYP_AST_COLLECT_SUBQUERY"):
    if "record_subquery_scope(" not in case_block(an, tag):
        bad.append(f"{AN}: {tag} does not record the scope its body imports")
sh = body(an, "check_body_shadowing")
for tag in ("CYP_AST_UNWIND", "CYP_AST_WITH", "CYP_AST_RETURN"):
    if tag not in sh:
        bad.append(f"{AN}: check_body_shadowing does not check {tag}")
if "expr_is_ident_named" not in sh:
    bad.append(f"{AN}: check_body_shadowing refuses an item that hands the name on unchanged")
if not re.search(r"with_projects_name\(w, nm\)\s*\|\|\s*\n?\s*name_list_has\(&a->base_layer, nm\)", an):
    bad.append(f"{AN}: a body's WITH can hide a base-layer name")
if not re.search(r"!name_list_has\(&a->base_layer, a->vars\.entries\[j\]\.name\)", an):
    bad.append(f"{AN}: a body's WITH ... WHERE can lose a base-layer name")

# ---- 2. the evaluator -----------------------------------------------------
si = body(ex, "subq_set_imports")
sf = body(ex, "subq_feed_row")
if "subq_name_imported(" not in si or "cypher_plan_set_import_context(import, true)" not in si:
    bad.append(f"{EXPR}: subq_set_imports does not import only the recorded names, as a base layer")
if "subq_name_imported(" not in sf:
    bad.append(f"{EXPR}: subq_feed_row feeds names the body does not import")
if len(re.findall(r"cypher_plan_set_import_context\(", ex)) != 1:
    bad.append(f"{EXPR}: an import context is set outside subq_set_imports")
for site in ("subq_evaluate", "subq_collect_eval"):
    blk = body(ex, site)
    for helper in ("subq_set_imports(", "subq_feed_row("):
        if helper not in blk:
            bad.append(f"{EXPR}: {site} does not use {helper[:-1]}")
# COLLECT, and a variable-length pattern comprehension's MATCH query,
# evaluate through subq_collect_eval
if "subq_collect_eval(" not in case_block(ex, "CYP_AST_COLLECT_SUBQUERY"):
    bad.append(f"{EXPR}: CYP_AST_COLLECT_SUBQUERY does not evaluate through subq_collect_eval")
if "subq_collect_eval(pc->inner_query" not in case_block(ex, "CYP_AST_PATTERN_COMP"):
    bad.append(f"{EXPR}: a pattern comprehension's MATCH query does not evaluate through "
               "subq_collect_eval")
if "record_subquery_scope(" not in case_block(an, "CYP_AST_PATTERN_COMP"):
    bad.append(f"{AN}: CYP_AST_PATTERN_COMP does not record the scope its MATCH query imports")

# ---- 3. the planner -------------------------------------------------------
pq = body(pl, "cypher_plan_query")
if not re.search(r"g_import_base_layer\s*=\s*false;", pq):
    bad.append(f"{PL}: cypher_plan_query does not consume the base-layer flag")
if not re.search(r"cypher_analyze_set_base_layer\(", pq):
    bad.append(f"{PL}: the body's analyzer is not told its base layer")
if re.search(r"g_import_base_layer\s*=\s*true", pl):
    bad.append(f"{PL}: the base-layer flag is set outside cypher_plan_set_import_context")
rs = body(pl, "with_scope_reset")
if not re.search(r"p->import_base_layer\s*&&\s*s\s*<\s*p->import_count", rs):
    bad.append(f"{PL}: with_scope_reset unbinds a base-layer import")
ss = body(pl, "with_scope_seal")
if not re.search(r"if \(p->import_base_layer\)", ss) or "keep[n_keep++] = s" not in ss:
    bad.append(f"{PL}: with_scope_seal drops a base-layer import")
if "top->scope_import_base = p->import_base_layer" not in ss:
    bad.append(f"{PL}: with_scope_seal does not mark a base-layer seal")
fe = body(pl, "plan_foreach")
if not re.search(r"memcpy\(bound_before, p->var_bound", fe) or \
   not re.search(r"p->var_bound\[i\]\s*=\s*bound_before != NULL", fe):
    bad.append(f"{PL}: plan_foreach leaves its names bound after the FOREACH")

# ---- 4. the executor ------------------------------------------------------
fi = body(ec, "scope_fill_imports")
if not re.search(r"row->values\[s\]\s*=\s*feed->values\[s\];", fi) or \
   not re.search(r"row->nulls\[s\]\s*=\s*feed->nulls\[s\];", fi):
    bad.append(f"{EX}: scope_fill_imports does not write the feed's value whatever the row holds")
if "scope_seal_released" not in fi:
    bad.append(f"{EX}: scope_fill_imports fills under a released seal")
seal = body(ec, "cypher_exec_scope_seal")
if not re.search(r"scope_fill_imports\(plan->scope_seal_top, rs, ctx\)", seal):
    bad.append(f"{EX}: the WITH's own Project or Aggregate is not filled")
if not re.search(r"scope_fill_imports\(plan, rs, ctx\)", seal):
    bad.append(f"{EX}: the WITH's top is not filled")

if bad:
    print("check-subquery-scope: a subquery body can lose the outer scope, or a FOREACH's names leak:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-subquery-scope: subquery bodies keep the outer scope as a base layer; FOREACH keeps its names")
PY
