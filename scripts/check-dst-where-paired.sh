#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-dst-where-paired.sh — a builder that renders a hop's inline
# destination properties renders the hop's WHERE too, or declines on it.
#
# THE CLASS
#
# A hop's destination carries two filters: its inline properties
# (`(n {id: 4723})`) and the WHERE the planner pushed into it
# (dst_where_expr).  A builder that renders only the first loses the
# second, and where its output seeds another walk -- the backward walk of
# the native multi-hop chain fast path takes its seeds as the terminals
# without checking them again -- the rows ignore any WHERE on the
# destination: `MATCH (a)-[:K]->(m)-[:L]->(n {id: 4723}) WHERE n.id < 4702`
# returns rows although the predicates contradict.
#
# WHAT IT FLAGS
#
# In src/query/cypher/*.c, a function that passes `X->dst_inline_props`
# to append_inline_props_sql and neither renders `X->dst_where_expr`
# (append_composite_where_sql / append_pushed_where_sql) nor declines on
# it (`X->dst_where_expr` in a condition), unless it is listed below with
# the reason it need not.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

# file:function -> why it need not render or decline the WHERE itself
GUARDED = {
    "cypher_exec_agg.c:try_topn_degree_pushdown":
        "runs only inside try_aggregate_pushdown, whose gate declines on "
        "dst_where_expr",
}
INLINE = re.compile(r"append_inline_props_sql\(\s*[^,]+,\s*[^,]+,\s*"
                    r"([A-Za-z_]\w*(?:\[[^\]]*\])?)\s*->\s*dst_inline_props")
bad = []
for path in sorted(glob.glob("src/query/cypher/*.c")):
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    funcs, cur = [], None
    for i, l in enumerate(lines):
        m = re.match(r"^([a-z_][a-z0-9_]*)\(", l)
        if m:
            cur = [m.group(1), i + 1, []]
            funcs.append(cur)
        if cur:
            cur[2].append(l.split("//", 1)[0])
    base = path.rsplit("/", 1)[-1]
    for name, start, body in funcs:
        text = "\n".join(body)
        if f"{base}:{name}" in GUARDED:
            continue
        for owner in sorted(set(INLINE.findall(text))):
            o = re.escape(owner)
            render = re.search(r"append_(?:composite|pushed)_where_sql\w*\([^;]*?"
                               + o + r"\s*->\s*dst_where_expr", text, re.S)
            # a decline: a condition naming the field whose statement
            # ends in a return or goto (no block opens first)
            decline = False
            for m in re.finditer(o + r"\s*->\s*dst_where_expr\b", text):
                rest = text[m.end():]
                stmt = rest.split(";", 1)[0]
                if "{" not in stmt and re.search(r"\b(return|goto)\b", stmt):
                    decline = True
                    break
            if not render and not decline:
                bad.append(f"{path}:{start}: {name}() renders {owner}->"
                           f"dst_inline_props but neither renders nor "
                           f"declines on {owner}->dst_where_expr")
if bad:
    print("check-dst-where-paired: a hop's WHERE is dropped beside its "
          "inline properties:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-dst-where-paired: OK -- every inline-property renderer handles "
      "the hop's WHERE")
PY
