#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-var-table-stamps.sh — a cache that resolves names against a
# variable table keys on the table's stamp, and an evaluation planned per
# row runs against a table of its own.
#
# THE CLASS
#
# A subquery with a full body (EXISTS { ... WITH ... }, COLLECT { ... })
# is planned again for each outer row.  The planner fills one static
# table for every planning, and a name in the body can take a different
# slot than in the last evaluation (the planner names an anonymous
# relationship in the tree, so from the second planning on the analyzer
# binds it ahead of the names after it).  An identifier node that caches
# its slot keyed by the table's address sees the same address with a new
# layout, so every outer row after the first reads its neighbour's slot:
# a count comes back null, and an aggregating WITH's WHERE answers for the
# first row only.  So such a cache keys on the table's stamp.
#
# WHAT IT FLAGS
#
#   1. CypherVarTable without a stamp, or a table change (init, add,
#      truncate) that does not renew it; a stamp counter that is not
#      backend-global and increasing.
#   2. A cache keyed on a variable table's address: a vars pointer cast to
#      void *, or compared with ==, in src/query.
#   3. A table built or changed by hand outside cypher_plan.h (a write to
#      a CypherVarTable's entries, count or capacity, or to an entry's
#      name) with no restamp or init of that table after the write in the
#      same function.  An entry's slot or kind may change in place: a
#      lookup returns the entry's index by name.
#   4. Exec-time code (cypher_expr.c, cypher_exec*.c) taking the
#      planner's shared table (cypher_plan_get_vars) instead of a copy
#      (cypher_plan_take_vars).
#   5. A runtime cache field on an AST node (check-fingerprint-fields.sh
#      lists them) whose key is not declared below, or a void * cache
#      field in cypher_ast.h.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"),
                 src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(text):
    """(name, start, body) for each top-level function body in text."""
    out = []
    for m in re.finditer(r"^(\w+)\s*\([^;{]*?\)\s*\{", text, re.M):
        depth, i = 0, m.end() - 1
        while i < len(text):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out.append((m.group(1), m.start(), text[m.end():i]))
    return out

def line_of(text, pos):
    return text.count("\n", 0, pos) + 1

bad = []

# 1. the table, its changes and the counter
PH = "src/query/cypher/cypher_plan.h"
ph = strip_comments(open(PH, encoding="utf-8").read())
st = re.search(r"typedef struct CypherVarTable\s*\{(.*?)\}\s*CypherVarTable;",
               ph, re.S)
if not st or not re.search(r"\buint64\s+stamp\s*;", st.group(1)):
    bad.append(f"{PH}: CypherVarTable has no uint64 stamp")
for fn in ("cypher_var_table_init", "cypher_var_table_add",
           "cypher_var_table_truncate"):
    m = re.search(r"\b" + fn + r"\s*\([^;{]*\)\s*\{(.*?)\n\}", ph, re.S)
    if not m:
        bad.append(f"{PH}: {fn} is missing")
    elif "cypher_var_table_restamp(" not in m.group(1):
        bad.append(f"{PH}: {fn} changes the table without renewing its "
                   f"stamp (cypher_var_table_restamp)")
PL = "src/query/cypher/cypher_planner.c"
pl = strip_comments(open(PL, encoding="utf-8").read())
m = re.search(r"cypher_var_table_next_stamp\s*\(void\)\s*\{(.*?)\n\}", pl, re.S)
if not m or not re.search(r"static\s+uint64\s+(\w+)\s*=\s*0\s*;", m.group(1)) \
        or not re.search(r"return\s*\+\+\s*\w+\s*;", m.group(1)):
    bad.append(f"{PL}: cypher_var_table_next_stamp is not a backend-global "
               f"pre-incremented counter (a stamp must never repeat or be 0)")

# 2..4 over the query sources
srcs = sorted(set(glob.glob("src/query/**/*.c", recursive=True)) |
              set(glob.glob("src/query/**/*.h", recursive=True)))
for path in srcs:
    raw = open(path, encoding="utf-8").read()
    text = strip_comments(raw)
    # 2. address keys
    for mm in re.finditer(r"\(\s*(?:const\s+)?void\s*\*\s*\)\s*[\w>.\-]*vars\b",
                          text):
        bad.append(f"{path}:{line_of(text, mm.start())}: a variable table's "
                   f"address used as a key ({mm.group(0)}); key on its stamp")
    # a table pointer (an operand that is a *vars name, not a member read
    # through it) on either side of == or !=, the other side not NULL
    for mm in re.finditer(r"[=!]=", text):
        left = re.split(r"&&|\|\||[(,;{?!]|\breturn\b", text[max(0, mm.start() - 120):mm.start()])[-1].strip()
        right = re.sub(r"^\s*\(\s*(?:const\s+)?void\s*\*\s*\)\s*", "",
                       text[mm.end():mm.end() + 120])
        right = re.split(r"&&|\|\||[),;?]", right)[0].strip()
        sides = [left, right]
        for i, side in enumerate(sides):
            if re.fullmatch(r"(?:\w+\s*(?:->|\.)\s*)*\w*vars", side) and \
               sides[1 - i] not in ("NULL", "0"):
                bad.append(f"{path}:{line_of(text, mm.start())}: a variable "
                           f"table compared by address ({left} {mm.group(0)} "
                           f"{right}); compare stamps")
                break
    if path == PH:
        continue
    # 3. hand-built tables restamp
    names = set(re.findall(r"\bCypherVarTable\s*\*?\s*(\w+)\s*[;=,)\[]", text))
    names.discard("CypherVarTable")
    for fname, start, body in functions(text):
        # the table's own fields, and an entry's name (what a lookup
        # matches; an entry's slot or kind does not move a lookup)
        for mm in re.finditer(r"\b(\w+)\s*(?:\.|->)\s*(entries|count|capacity)"
                              r"\s*(?:=(?!=)|\+\+|--)"
                              r"|\b(\w+)\s*(?:\.|->)\s*entries\s*\[[^\]]*\]\s*\.\s*"
                              r"(name|name_len)\s*=(?!=)", body):
            base = mm.group(1) or mm.group(3)
            field = mm.group(2) or "entries[].%s" % mm.group(4)
            pre = body[max(0, mm.start() - 12):mm.start()]
            is_table = base in names or re.search(r"(?:\.|->)\s*$", pre) \
                and base.endswith("vars")
            if not is_table:
                continue
            # a restamp (or init) of this table must follow the write: one
            # before it stamped other contents
            if re.search(r"cypher_var_table_(?:restamp|init)\s*\(\s*&?\s*"
                         r"(?:\w+\s*(?:->|\.)\s*)*" + re.escape(base) +
                         r"\s*\)", body[mm.end():]):
                continue
            bad.append(f"{path}:{line_of(text, start + mm.start())}: "
                       f"{fname} changes a variable table by hand "
                       f"({base}.{field}) and never restamps it")
            break
    # 4. exec-time code runs against a table of its own
    if re.search(r"src/query/cypher/cypher_(?:expr|exec\w*)\.c$", path):
        for mm in re.finditer(r"\bcypher_plan_get_vars\s*\(", text):
            bad.append(f"{path}:{line_of(text, mm.start())}: exec-time code "
                       f"takes the planner's shared table; the next planning "
                       f"(a subquery in the body) resets it -- use "
                       f"cypher_plan_take_vars()")

# 5. every runtime cache on an AST node declares its key
KEYS = {
    "CypherAstIdent.slot_cache_stamp": "stamp",
    "CypherAstIdent.slot_cache": "stamp",
    "CypherAstBinaryOp.left_invariant": "node",
    "CypherAstBinaryOp.right_invariant": "node",
    "CypherAstBinaryOp.inv_classified": "node",
    "CypherAstBinaryOp.left_inv_gen": "generation",
    "CypherAstBinaryOp.right_inv_gen": "generation",
    "CypherAstBinaryOp.left_inv_cache": "generation",
    "CypherAstBinaryOp.right_inv_cache": "generation",
    "CypherAstFuncCall.direct_resolved": "node",
    "CypherAstFuncCall.direct_fn": "node",
    "CypherAstLiteralInt.cached_jsonb": "node",
    "CypherAstLiteralInt.jsonb_built": "node",
    "CypherAstLiteralFloat.cached_jsonb": "node",
    "CypherAstLiteralFloat.jsonb_built": "node",
    "CypherAstLiteralString.cached_jsonb": "node",
    "CypherAstLiteralString.jsonb_built": "node",
    "CypherAstLiteralBool.cached_jsonb": "node",
    "CypherAstLiteralBool.jsonb_built": "node",
}
# stamp: the variable table's stamp; generation: a backend-global counter
# that never repeats (filter_scan_gen); node: a function of the node alone
FP = "scripts/check-fingerprint-fields.sh"
runtime = [a + "." + b for a, b in re.findall(
    r'\(\s*"(\w+)"\s*,\s*"(\w+)"\s*\)\s*:\s*_RUNTIME\b', open(FP, encoding="utf-8").read())]
# No entry tagged _RUNTIME means the tag was renamed or dropped, not that
# the evaluator keeps no caches: say so rather than report every key below
# as stale.
if not runtime:
    bad.append(f"{FP}: no entry tagged _RUNTIME; this check finds the "
               f"evaluator's runtime caches by that tag")
for f in runtime:
    if f not in KEYS:
        bad.append(f"{FP}: runtime cache {f} declares no key here; a cache an "
                   f"evaluation planned per row reads must key on a stamp, a "
                   f"generation, or the node alone")
for f in KEYS:
    if f not in runtime:
        bad.append(f"scripts/check-var-table-stamps.sh: {f} is not a runtime "
                   f"cache in {FP}; remove it here")
AST = "src/query/cypher/cypher_ast.h"
ast = strip_comments(open(AST, encoding="utf-8").read())
for mm in re.finditer(r"\bvoid\s*\*\s*(\w*cache\w*)\s*;", ast):
    bad.append(f"{AST}:{line_of(ast, mm.start())}: {mm.group(1)} is a cache "
               f"keyed by an address; key it on a stamp or a generation")

if bad:
    print("check-var-table-stamps: a name could resolve against another "
          "evaluation's variable table:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-var-table-stamps: OK")
PY
