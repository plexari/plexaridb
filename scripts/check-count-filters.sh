#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-count-filters.sh — a count fast path that matches through a Filter
# renders the Filter into its own query or declines.
#
# THE CLASS
#
# An aggregate tier (a fast path for an Aggregate; see the glossary's
# "tier") recognizes Aggregate > [Filter] > Expand and answers without
# building the rows, so the Filter's predicates are its to render.  A tier
# that renders the Filter only under some condition -- for example only
# when the hop's end has a name -- answers without it otherwise:
# MATCH (:V)-[r:T]->() WHERE id(r) = 999999 RETURN count(r) then counts
# every relationship, and so do type(r) = 'NOPE', a WITH between and a
# grouped count, and under a tenant it counts all of the tenant's.  The
# fast-path differential catches such a tier only if a switch turns the
# tier off and its generator draws predicates on a relationship's id and
# type, hence rules 5 and 6.
#
# THE RULE
#
#   1. Every function of cypher_exec_agg.c that steps past a Filter node is
#      classified below: it renders the Filter (reads its predicate), it
#      declines when the Filter is there, or it steps past for the plan's
#      shape alone and answers through another classified function.  A new
#      one fails until classified.
#   2. Where a Filter is translated (try_translate_filter_to_sql), its
#      presence alone decides: a hop whose end has no name declines, and
#      no render is gated on anything else (`interposed_filter && ...`).
#   3. A tier that takes the interposed Filter declines on it, translates
#      it, or is listed as rendering the SQL its caller translated.
#   4. The top degree tier serves a bare scan only (a Filter between the
#      hop and its scan restricts the sources, which it never renders).
#   5. The count over one hop and the grouped count have switches
#      (plexaridb.count_match_pushdown, plexaridb.aggregate_pushdown) that
#      gate them in exec_aggregate and are classified in the fast-path
#      manifest.
#   6. The fast-path generator draws counts under a WHERE on a
#      relationship's id and type (QueryGen.rel_pred_count), and the
#      differential runs them.
# test/sql/plexaridb_gql_cypher.sql ("A count over one hop keeps the Filter
# above it") checks 18 forms six ways, under a tenant among them.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

AG = "src/query/cypher/cypher_exec_agg.c"
GEN = "test/fastpath/gen.py"
DIFF = "test/fastpath/fastpath_diff.py"
MAN = "test/fastpath/switches.txt"

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

code = strip_comments(open(AG, encoding="utf-8").read())

def bodies(text):
    out = {}
    for m in re.finditer(r"^(\w+)\s*\(([^;{]*?)\)\s*\{", text, re.M):
        depth, i = 0, m.end() - 1
        while i < len(text):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out[m.group(1)] = (m.group(2), text[m.end():i])
    return out

fns = bodies(code)
bad = []

# 1. functions that step past a Filter node
STEP = re.compile(r"tag\s*[!=]=\s*CYP_PLAN_FILTER")
CLASS = {
    # renders the Filter it steps past
    "try_count_match_pushdown": ("RENDERS", r"try_translate_filter_to_sql\s*\(\s*interposed_filter->predicate"),
    "try_aggregate_pushdown": ("RENDERS", r"try_translate_filter_to_sql\s*\(\s*interposed_filter->predicate"),
    "try_count_distinct_dst": ("RENDERS", r"f->predicate"),           # the emitter's decided quantifier only
    "try_predicated_frontier": ("RENDERS", r"filt->predicate"),       # the quantifier it decides
    "try_fof_meet_pushdown": ("RENDERS", r"fil->predicate"),          # the id NEQ it evaluates
    "try_fof_anti_count": ("RENDERS", r"fil->predicate"),
    "try_count_frontier_pushdown": ("RENDERS", r"conjuncts_within\s*\(\s*pa"),  # only conjuncts the walk decides
    # steps past for the plan's shape alone
    "count_reuse_slots": ("SHAPE", r"continue\s*;"),                  # the hops below, not the rows
    "exec_aggregate": ("SHAPE", r"try_count_degree_pushdown\s*\(\s*agg\s*,\s*dexp\s*,\s*dscan\s*,\s*dfilter"),
}
for name, (params, body) in sorted(fns.items()):
    if not STEP.search(body):
        continue
    if name not in CLASS:
        bad.append(f"{AG}: {name} steps past a Filter node and is not classified "
                   f"(renders, declines, or shape) in scripts/check-count-filters.sh")
        continue
    cls, proof = CLASS[name]
    if not re.search(proof, body, re.S):
        bad.append(f"{AG}: {name} ({cls}) no longer holds: {proof}")
for name in sorted(set(CLASS) - set(fns)):
    bad.append(f"scripts/check-count-filters.sh: {name} is classified but no longer "
               f"defined in {AG} (stale)")

# 2. a translated Filter: presence alone decides; a nameless end declines
for name, (params, body) in sorted(fns.items()):
    if "try_translate_filter_to_sql(" not in body or name == "try_translate_filter_to_sql":
        continue
    if re.search(r"if\s*\(\s*interposed_filter\s*&&", body):
        bad.append(f"{AG}: {name} renders the interposed Filter under another "
                   f"condition (`interposed_filter && ...`): served otherwise, "
                   f"it counts the rows the Filter drops")
    if not re.search(r"if\s*\(\s*exp->dst_var\s*==\s*NULL\s*\)\s*return\s+NULL\s*;\s*"
                     r"filter_sql\s*=\s*try_translate_filter_to_sql", body):
        bad.append(f"{AG}: {name} translates the Filter without declining a hop "
                   f"whose end has no name (exp->dst_var == NULL)")

# 3. tiers that take the interposed Filter
BY_CALLER = {"try_dst_grouped_pushdown", "try_topn_degree_pushdown"}  # render filter_sql
for name, (params, body) in sorted(fns.items()):
    if not re.search(r"CypherPlanFilter\s*\*\s*interposed_filter", params):
        continue
    declines = re.search(r"interposed_filter\s*!=\s*NULL\s*\)\s*return\s+NULL", body) or \
               re.search(r"\|\|\s*interposed_filter\s*!=\s*NULL\s*\)\s*return\s+NULL", body)
    translates = "try_translate_filter_to_sql(interposed_filter->predicate" in body
    if name in BY_CALLER:
        if not re.search(r"char\s*\*\s*filter_sql", params) or "appendStringInfoString(&sql, filter_sql)" not in body:
            bad.append(f"{AG}: {name} is listed as rendering its caller's filter_sql "
                       f"and no longer does")
        continue
    if not (declines or translates):
        bad.append(f"{AG}: {name} takes the interposed Filter and neither declines "
                   f"on it nor translates it")
ap = fns.get("try_aggregate_pushdown", ("", ""))[1]
for callee in sorted(BY_CALLER):
    if not re.search(callee + r"\s*\(\s*agg\s*,\s*exp\s*,\s*interposed_filter\s*,\s*filter_sql", ap):
        bad.append(f"{AG}: try_aggregate_pushdown no longer hands {callee} the "
                   f"filter_sql it translated")

# 4. the top degree tier serves a bare scan only
tn = fns.get("try_topn_degree_pushdown", ("", ""))[1]
if re.search(r"while\s*\([^)]*tag\s*==\s*CYP_PLAN_FILTER", tn):
    bad.append(f"{AG}: try_topn_degree_pushdown walks past a Filter between the hop "
               f"and its scan, which its SQL never renders")

# 5. the switches
ex = fns.get("exec_aggregate", ("", ""))[1]
for sw, fn in (("plexaridb_count_match_pushdown", "try_count_match_pushdown"),
               ("plexaridb_aggregate_pushdown", "try_aggregate_pushdown")):
    if not re.search(r"if\s*\(\s*" + sw + r"\s*\)\s*\{\s*CypherResultSet\s*\*\s*\w+\s*=\s*" + fn, ex):
        bad.append(f"{AG}: exec_aggregate does not gate {fn} on {sw}")
man = open(MAN, encoding="utf-8").read()
for g in ("plexaridb.count_match_pushdown", "plexaridb.aggregate_pushdown"):
    if not re.search(r"^" + re.escape(g) + r"\s+fallback\s+off\b", man, re.M):
        bad.append(f"{MAN}: {g} is not classified as a fallback (off)")

# 6. the generator draws relationship predicates under counts
gen = open(GEN, encoding="utf-8").read()
m = re.search(r"def rel_pred_count\(self\).*?(?=\n    def )", gen, re.S)
if m is None or "id(r)" not in m.group(0) or "type(r)" not in m.group(0) or '"pattern_count"' not in m.group(0):
    bad.append(f"{GEN}: QueryGen.rel_pred_count does not draw counts under id(r) "
               f"and type(r) in the pattern_count family")
diff = open(DIFF, encoding="utf-8").read()
if not re.search(r"reads\s*\+=\s*\[qg\.rel_pred_count\(\)", diff) or \
        not re.search(r'"--rel-pred-reads",\s*type=int,\s*default=[1-9]', diff):
    bad.append(f"{DIFF}: the differential does not run QueryGen.rel_pred_count")

if bad:
    print("check-count-filters: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-count-filters: OK (every count tier that steps past a Filter renders "
      "it or declines; the switches and the generator hold)")
PY
