#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-vector-search.sh -- the vector search applies the label and every
# condition of the scan it replaces before it chooses the k.
#
# THE CLASS
#
# With plexaridb.optimizer_vector_search on, `ORDER BY
# cosineSimilarity(n.v, q) DESC LIMIT k` over a scan is served by the
# vector search over the stored embeddings.  A search that takes the k
# nearest of every embedding and only then joins the label, dropping the
# scan's inline properties and pushed predicates, answers wrongly:
#   MATCH (n:L) WHERE n.name <> 'alpha' ... LIMIT 3   answers alpha;
#   MATCH (n:L {name: 'beta'}) ... LIMIT 3            answers alpha;
#   MATCH (n:L) ... LIMIT 3   answers one row when another label's
#                             vectors lie nearer.
#
# WHAT IT CHECKS (cypher_planner.c, cypher_exec.c, the fast-path generator)
#
#   1. The rewrite is switched (plexaridb_opt_vector_search) and held off
#      in test/fastpath/switches.txt (exempt off: it ranks the stored
#      embedding, not the property the query names, and
#      check-fastpath-manifest.sh ties that to its default), keeps the
#      scan it replaces on the search (ann->scan), and declines (leaves
#      the scan and Sort in place) on a scan that narrows by id.
#   2. exec_ann_search runs that scan over its candidates (an id list,
#      the LIMIT, SKIP and sort hints for the operators above cleared)
#      through the dispatcher, takes wider batches until k pass, runs the
#      scan as written once the ranking is exhausted, and filters no label
#      itself after the top k.
#   3. It declines -- the scan as written -- under every scope input:
#      the statement's scope (cypher_exec_scope_active: allowed labels and
#      edge types, the tenant, the ACL predicates --
#      check-scope-tiers.sh and check-exec-context-scope.sh hold it to
#      every scoping setting) and a graph other than the default.
#   4. The fast-path differential draws vector shapes (gen.py's
#      vector_read, fastpath_diff.py's --vector-reads); while the rewrite
#      is held off they run the scan and the Sort on both legs.
#
# Exit 0 when clean, 1 with the findings otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PLANNER="${1:-src/query/cypher/cypher_planner.c}"
EXEC="${2:-src/query/cypher/cypher_exec.c}"
GEN="${3:-test/fastpath/gen.py}"
DIFF="${4:-test/fastpath/fastpath_diff.py}"

python3 - "$PLANNER" "$EXEC" "$GEN" "$DIFF" <<'PY'
import re, sys

PL, EX, GEN, DIFF = sys.argv[1:5]
bad = []

def load(path):
    raw = open(path, encoding="utf-8").read()
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  raw, flags=re.S)

def body(code, name):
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

pl = load(PL)
ex = load(EX)

# ---- 1. the rewrite -------------------------------------------------------
op = body(pl, "cypher_optimize_plan")
if not re.search(r"CYP_PLAN_LIMIT\s*&&\s*plexaridb_opt_vector_search", op):
    bad.append(f"{PL}: the vector-search rewrite is not switched by plexaridb_opt_vector_search")
if not re.search(r"ann->scan\s*=\s*scan_node;", op):
    bad.append(f"{PL}: the search does not keep the scan it replaces (ann->scan)")
for field in ("node_id_filter", "id_list_filter", "id_subquery_sql"):
    if not re.search(r"scan_node->" + field, op):
        bad.append(f"{PL}: the rewrite does not decline on a scan narrowed by {field}")
switches = open("test/fastpath/switches.txt", encoding="utf-8").read()
if not re.search(r"^plexaridb\.optimizer_vector_search\s+exempt\s+off\b", switches, re.M):
    bad.append("test/fastpath/switches.txt: plexaridb.optimizer_vector_search is not held off "
               "(exempt off): the search ranks the stored embedding, not the property")

# ---- 2. the search --------------------------------------------------------
an = body(ex, "exec_ann_search")
if not an:
    bad.append(f"{EX}: exec_ann_search not found")
else:
    for pat, what in [
            (r"over\.id_list_filter\s*=\s*ids;", "runs the scan over its candidates as an id list"),
            (r"over\.limit_hint\s*=\s*-1;", "clears the scan's LIMIT hint"),
            (r"over\.skip_hint\s*=\s*-1;", "clears the scan's SKIP hint"),
            (r"over\.sort_hint_count\s*=\s*0;", "clears the scan's sort hints"),
            (r"cypher_exec_plan\(\(CypherPlanNode \*\) &over,", "runs that scan through the dispatcher"),
            (r"fetch\s*\*=\s*4;", "takes a wider batch while fewer than k pass"),
            (r"got\s*<\s*fetch[^\n]*\n[^\n]*\n[^\n]*\n[^\n]*cypher_exec_plan\(\(CypherPlanNode \*\) ann->scan",
             "runs the scan as written once the ranking is exhausted")]:
        if not re.search(pat, an):
            bad.append(f"{EX}: exec_ann_search no longer {what}")
    if re.search(r"append_label_|node_labels", an):
        bad.append(f"{EX}: exec_ann_search filters a label itself, after the top k")

# ---- 3. scope -------------------------------------------------------------
sc = body(ex, "ann_scope_set")
for pat, what in [
        (r"\bcypher_exec_scope_active\s*\(\s*ctx\s*\)", "the statement's scope (cypher_exec_scope_active)"),
        (r"pdb_ctx_default_graph", "a graph other than the default")]:
    if not re.search(pat, sc):
        bad.append(f"{EX}: the vector search does not decline under {what} (ann_scope_set)")
if not re.search(r"ann_scope_set\(ctx\)", an):
    bad.append(f"{EX}: exec_ann_search does not ask ann_scope_set")

# ---- 4. the differential -------------------------------------------------
g = open(GEN, encoding="utf-8").read()
d = open(DIFF, encoding="utf-8").read()
if not re.search(r"def vector_read\(self\)", g) or not re.search(r"def vector\(self\)", g):
    bad.append(f"{GEN}: the generator draws no vector-search shapes")
if not re.search(r"qg\.vector_read\(\) for _ in range\(a\.vector_reads\)", d):
    bad.append(f"{DIFF}: the differential runs no vector-search shapes")

if bad:
    print("check-vector-search: the vector search can skip the scan's conditions:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-vector-search: the search applies the scan it replaces before the k, and declines under scope")
PY
