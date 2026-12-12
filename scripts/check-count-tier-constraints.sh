#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-count-tier-constraints.sh — a count tier (a fast path for a count;
# see the glossary's "tier") renders, or declines on, every constraint the
# planner put on the hop it counts.
#
# THE CLASS
#
# The planner moves predicates into the Expand they constrain
# (dst_where_expr, an `id(b) IN pdb_sql(...)` into dst_id_subquery_sql,
# ...) and drops the Filter that held them, so a count tier sees the
# constraint only as a field of the hop.  A tier that does not read the
# field counts as if it were not there: a degree count answers
# `MATCH (a)<-[:T]-(n) WHERE n.k = 3 RETURN a.id, count(n)` with every
# neighbor rather than those with k = 3, and a match count counts every
# edge rather than those an id subquery admits.
#
# WHAT IT FLAGS
#
# A try_* function in src/query/cypher/cypher_exec_agg.c that touches a
# CypherPlanExpand and does not name each constraint field below (to
# render it or decline on it), unless it checks its hops with a helper
# that declines on all of them, or is listed below with the reason it
# need not.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

PATH = "src/query/cypher/cypher_exec_agg.c"
FIELDS = ["dst_where_expr", "dst_inline_props", "edge_where_expr",
          "edge_inline_props", "dst_id_subquery_sql",
          "dst_id_subquery_sql_param_name", "spatial_box",
          "anti_join_count", "same_src_dst",
          "edge_already_bound", "triadic_src_var", "sample_limit"]
# helpers that decline on every field above
HELPERS = ["w207_plain_hop("]
# function -> why it need not name the fields itself
GUARDED = {
    "try_topn_degree_pushdown":
        "runs only inside try_aggregate_pushdown, after its constraint gate",
    "try_dst_grouped_pushdown":
        "runs only inside try_aggregate_pushdown, after its constraint gate",
}
lines = open(PATH, encoding="utf-8", errors="replace").read().split("\n")
funcs, cur = [], None
for i, l in enumerate(lines):
    m = re.match(r"^([a-z_][a-z0-9_]*)\(", l)
    if m:
        cur = [m.group(1), i + 1, []]
        funcs.append(cur)
    if cur:
        cur[2].append(l.split("//", 1)[0])
bad = []
for name, start, body in funcs:
    text = "\n".join(body)
    if not name.startswith("try_") or not re.search(r"CypherPlanExpand\s*\*", text):
        continue
    if name in GUARDED or any(h in text for h in HELPERS):
        continue
    missing = [f for f in FIELDS
               if not re.search(r"(->|\.)" + f + r"\b", text)]
    if missing:
        bad.append(f"{PATH}:{start}: {name}() names neither a render nor a "
                   f"decline for: {', '.join(missing)}")
if bad:
    print("check-count-tier-constraints: a count tier ignores a constraint "
          "on the hop it counts:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-count-tier-constraints: OK -- every count tier renders or "
      "declines each hop constraint")
PY
