#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-cypher-sql-order.sh — the ORDER BY a Cypher pushdown writes for a
# Cypher key goes through one emitter, cypher_append_sql_order_key.
#
# THE CLASS
#
# A pushdown that writes ORDER BY ... LIMIT into SQL lets PostgreSQL
# choose the rows, so the SQL order must be the executor's.  jsonb's own
# order is not: it sorts a stored JSON null below every value, lists by
# their length first and temporals by their key names; the database
# collation orders strings case-insensitively where Cypher compares
# bytes; and `DESC NULLS LAST` puts nulls where Cypher does not.  An
# emitter that spells the order its own way, even one that reproduces the
# comparator's rules by hand, can keep rows under a pushed LIMIT that the
# executor's Sort would not keep.  The one emitter orders by the operator
# class built on the executor's comparator (plexaridb.pdb_cypher_order_ops),
# so the two agree by construction.
#
# WHAT IT FLAGS
#
# In src/query/cypher/*.c, outside cypher_append_sql_order_key:
#   - a string literal holding ORDER BY followed by a property read
#     (`properties->`), or a property-read literal written after an
#     ORDER BY literal (before the next LIMIT literal, in the same
#     function; a literal opening with AND or WHERE is a predicate, not a
#     key) with no call to the emitter between them -- the key written
#     piecewise;
#   - a string literal holding an SQL direction or null placement (DESC,
#     ASC, NULLS LAST, NULLS FIRST), unless its function is listed below
#     with the number of such literals it holds and why its order is not
#     a Cypher key's.  A new site fails until it goes through the emitter
#     or is listed here with its reason.
#
# Usage: check-cypher-sql-order.sh [source-dir]   (default src/query/cypher)
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
SRC="${1:-src/query/cypher}"

SRC="$SRC" python3 - <<'PY'
import glob, os, re, sys

# file:function -> (literals allowed, why the order is not a Cypher key's)
ALLOWED = {
    "cypher_exec.c:exec_ann_search": (3, "a computed similarity score: the search's, or under a scope the cosine or euclidean score of the visible nodes"),
    "cypher_exec.c:exec_show_transactions": (1, "a catalog listing"),
    "cypher_query.c:pdb_slow_query_log": (1, "a catalog listing"),
    "cypher_exec_agg.c:build_tree_pushdown_sql_csr": (1,
        "aggregate columns only (count, sum): integers, never null"),
    "cypher_exec_agg.c:try_aggregate_tree_pushdown": (1,
        "aggregate columns only (sum): integers, never null"),
    "cypher_exec_agg.c:try_dst_grouped_pushdown": (1,
        "aggregate columns only (count, sum): integers, never null"),
    "cypher_exec_agg.c:try_scan_grouped_pushdown": (1,
        "aggregate columns only; its group keys use the emitter"),
    "cypher_exec_agg.c:try_topn_degree_pushdown": (1,
        "the count column only: an integer, never null"),
    "cypher_exec_agg.c:try_aggregate_pushdown": (1,
        "count or node id, no LIMIT: the groups are built in C"),
    "cypher_func.c:scope_refusal_hint": (1, "an error hint naming a Cypher form, not SQL"),
    "cypher_lexer.c:cypher_token_type_name": (2, "token names, not SQL"),
    "cypher_parser.c:cypher_ast_print": (2, "AST printing, not SQL"),
    "cypher_planner.c:plan_print_walk": (2, "plan printing, not SQL"),
}
EMITTER = "cypher_expr.c:cypher_append_sql_order_key"

DIRECTION = re.compile(r"\b(DESC|ASC)\b|NULLS (LAST|FIRST)")
FUNC = re.compile(r"^([a-z_][a-z0-9_]*)\(")
LIT = re.compile(r'"((?:[^"\\]|\\.)*)"')

WINDOW = 40     # lines an ORDER BY's keys are written in

counts, bad = {}, []
for path in sorted(glob.glob(os.path.join(os.environ["SRC"], "*.c"))):
    base = os.path.basename(path)
    fn = "?"
    in_comment = False
    order_at = None         # line of the open ORDER BY literal
    order_keys = []         # property-read literals since it
    order_emitted = False   # an emitter call since it

    def close_order():
        global order_at, order_keys, order_emitted
        if order_at is not None and order_keys and not order_emitted:
            for kno, klit in order_keys:
                bad.append(f"{path}:{kno}: an ORDER BY key (line {order_at}) "
                           f"written outside the emitter: \"{klit[:80]}\"")
        order_at, order_keys, order_emitted = None, [], False

    for no, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        m = FUNC.match(line)
        if m:
            close_order()
            fn = m.group(1)
        code = line
        # drop comments: /* ... */ spans and // tails
        if in_comment:
            if "*/" not in code:
                continue
            code = code.split("*/", 1)[1]
            in_comment = False
        code = re.sub(r"/\*.*?\*/", "", code)
        if "/*" in code:
            code, in_comment = code.split("/*", 1)[0], True
        code = code.split("//", 1)[0]
        site = f"{base}:{fn}"
        if order_at is not None and no - order_at > WINDOW:
            close_order()
        if "cypher_append_sql_order_key(" in code and order_at is not None:
            order_emitted = True
        for lit in LIT.findall(code):
            if site == EMITTER:
                continue
            if order_at is not None and "LIMIT" in lit:
                close_order()
            if "ORDER BY" in lit:
                close_order()
                order_at = no
                tail = lit.split("ORDER BY", 1)[1]
                if "properties->" in tail:
                    order_keys.append((no, lit))
            elif (order_at is not None and "properties->" in lit and
                  not re.match(r"\s*(AND|WHERE)\b", lit)):
                order_keys.append((no, lit))    # a key, not a predicate
            if DIRECTION.search(lit):
                counts[site] = counts.get(site, 0) + 1
                if site not in ALLOWED:
                    bad.append(f"{path}:{no}: SQL order literal in {fn}(), "
                               f"not listed: \"{lit[:80]}\"")

    close_order()

for site, n in sorted(counts.items()):
    if site in ALLOWED and n > ALLOWED[site][0]:
        bad.append(f"{site}: {n} order literals, {ALLOWED[site][0]} listed "
                   f"({ALLOWED[site][1]})")

if bad:
    print("check-cypher-sql-order: an ORDER BY for a Cypher key must go "
          "through cypher_append_sql_order_key (Cypher's order, the "
          "executor's comparator):")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-cypher-sql-order: OK -- every Cypher-key ORDER BY goes through "
      "the emitter")
PY
