#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-planner-ast-strings.sh — what the planner or the analyzer stores
# into the statement's tree is allocated in the tree's own memory.
#
# THE CLASS
#
# The planner names anonymous nodes and relationships (_anon_N,
# _anon_e_N) by writing the name into the pattern node.  A subquery's
# inner query (EXISTS { ... WITH ... }) is planned again for each outer
# row, in a memory context deleted after the evaluation.  A name
# pstrdup'd there is freed with that context, and the next evaluation reads
# freed memory: what it finds depends on allocation order, and a name that
# happens to read as `m` makes `MATCH (n)-->(m) WITH m` fail with "m
# already defined as relationship".
#
# Planning must not write the tree in other ways either: replacing a
# MATCH's or WITH's WHERE with the simplifier's rebuilt one or ANDing it
# with the predicates peeled from outer inline properties, stripping the
# conjuncts pushed into scans out of the tree's own ANDs, compacting an
# inline-property map, or rewriting an ORDER BY expression in place.  The
# next planning of a subquery body then finds the tree changed and its
# memory freed, so COUNT { MATCH (n)-->(x) WHERE x.k IN [1, 2] AND x.k = 1
# AND x:L WITH x RETURN x } answers right for the first outer row and
# wrong after it.
#
# WHAT IT FLAGS
#
#   1. In src/query/cypher/cypher_planner.c, an assignment of a pstrdup /
#      psprintf / palloc'd string to the variable of a node or
#      relationship pattern (a CypherAstNodePattern or CypherAstRelPattern,
#      or a path's variable).  Use ast_strdup(node, name), which allocates
#      in the node's context.
#   2. In cypher_planner.c, any other write into a field of a CypherAst*
#      node -- an assignment, or cypher_ast_list_append into its list --
#      unless the function made that node itself (MAKE_AST, palloc, or
#      planner_ast_copy, as the variable's latest assignment before the
#      write), the write is a name by ast_strdup, or it is
#      normalize_reversed_leaf's in-place normalization (it re-points the
#      node's own children and operator: no planner memory, idempotent).
#      A write through a CypherAstNode ** parameter is allowed only into
#      the callers' own accumulators (where_acc, conjuncts, scalar_out,
#      pattern_out).
#   3. In cypher_analyze.c, the RETURN * scope list stored on the RETURN
#      node from analyzer memory, a pattern's variable given a pstrdup /
#      psprintf'd name (the CREATE pattern's anonymous node), or a list of
#      a node the analyzer did not make grown (cypher_ast_list_append)
#      outside the node's own memory context.  A list grown that way in a
#      body's per-row analysis memory, such as the clause list of the NEXT
#      rewrite, is freed after the first row, and the second row of
#      COLLECT { ... RETURN v NEXT WITH v WHERE ... RETURN ... } crashes.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

PL = "src/query/cypher/cypher_planner.c"
src = open(PL, encoding="utf-8").read()
text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src,
              flags=re.S)

# variables declared as AST pattern pointers anywhere in the file
ast_vars = set(re.findall(
    r"CypherAst(?:NodePattern|RelPattern|PatternPath)\s*\*\s*(\w+)", text))
bad = []
for m in re.finditer(r"\b(\w+)\s*->\s*variable\s*=\s*(pstrdup|psprintf|palloc|pnstrdup)\b",
                     text):
    if m.group(1) in ast_vars:
        line = text.count("\n", 0, m.start()) + 1
        bad.append(f"{PL}:{line}: {m.group(1)}->variable = {m.group(2)}(...) "
                   f"stores planner memory into the statement's tree; use "
                   f"ast_strdup({m.group(1)}, ...)")
if "ast_strdup(void *ast_node" not in text or \
   "GetMemoryChunkContext(ast_node)" not in text:
    bad.append(f"{PL}: ast_strdup does not allocate in the node's own "
               f"context")

# the analyzer's RETURN * scope list, stored on the statement's tree
AN = "src/query/cypher/cypher_analyze.c"
an = re.sub(r"/\*.*?\*/", "", open(AN, encoding="utf-8").read(), flags=re.S)
if re.search(r"r->star_hidden(?:\[[^\]]*\])?\s*=\s*(?:palloc|pstrdup)", an) or \
   "GetMemoryChunkContext(r)" not in an:
    bad.append(f"{AN}: the RETURN * scope list is stored on the statement's "
               f"tree from analyzer memory; allocate it in the tree's "
               f"context (GetMemoryChunkContext(r))")
# 2. no other planner write reaches the statement's tree
def functions(text):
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
        yield m.group(1), m.group(2), m.end() - 1, i

FRESH = re.compile(r"\s*(?:\(\s*\w+\s*\*\s*\)\s*)?(?:MAKE_AST|palloc0?|planner_ast_copy)\s*\(")
OUTPUTS = {"where_acc", "conjuncts", "scalar_out", "pattern_out"}
IN_PLACE_OK = {"normalize_reversed_leaf"}
for fname, params, o, k in functions(text):
    if fname in IN_PLACE_OK:
        continue
    body = text[o:k]
    decls = params + ";" + body
    ast_vars = {d.group(2) for d in re.finditer(r"\b(CypherAst\w*)\s*\*\s*(\w+)\s*(?=[=;,)\[])", decls)}
    out_params = {d.group(1) for d in re.finditer(r"CypherAstNode\s*\*\*\s*(\w+)", params)}

    def fresh_before(var, pos):
        last = None
        for am in re.finditer(r"\b%s\s*=(?!=)" % re.escape(var), body[:pos]):
            before = body[:am.start()].rstrip()
            if before.endswith("*") and not re.search(r"\w\s*\*$", before):
                continue    # *v = *x fills v, made fresh before
            last = am
        if last is None:
            return False
        return FRESH.match(body, last.end()) is not None

    for wm in re.finditer(r"(?<![\w>.])(\w+)((?:\s*(?:->|\.)\s*\w+(?:\[[^\]]*\])?)+)\s*=(?!=)", body):
        var = wm.group(1)
        if var not in ast_vars or "->" not in wm.group(2)[:4] + wm.group(2):
            continue
        if fresh_before(var, wm.start()):
            continue
        rhs = body[wm.end():wm.end() + 60].lstrip()
        if re.match(r"variable\s*$", wm.group(2).split("->")[-1].strip()) and rhs.startswith("ast_strdup"):
            continue
        line = text.count("\n", 0, o + wm.start()) + 1
        bad.append(f"{PL}:{line}: {fname} writes {var}{wm.group(2).replace(' ', '')} "
                   f"into a node of the statement's tree; plan over a copy "
                   f"(planner_ast_copy) and leave the tree as written")
    for lm in re.finditer(r"cypher_ast_list_append\s*\(\s*&\s*(\w+)\s*->", body):
        var = lm.group(1)
        if var in ast_vars and not fresh_before(var, lm.start()):
            line = text.count("\n", 0, o + lm.start()) + 1
            bad.append(f"{PL}:{line}: {fname} appends to a list of {var}, a node "
                       f"of the statement's tree")
    for pm in re.finditer(r"(?<![\w>.])\*\s*(\w+)\s*=(?!=)|(?<![\w>.])(\w+)\s*\[[^\]]*\]\s*=(?!=)", body):
        var = pm.group(1) or pm.group(2)
        if var in out_params and var not in OUTPUTS:
            line = text.count("\n", 0, o + pm.start()) + 1
            bad.append(f"{PL}:{line}: {fname} writes through {var}, a "
                       f"CypherAstNode ** that may point into the statement's tree")

# 3b. the analyzer's names stored on pattern nodes
an_nl = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"),
               open(AN, encoding="utf-8").read(), flags=re.S)
for m in re.finditer(r"\b(\w+)\s*->\s*variable\s*=\s*(pstrdup|psprintf|pnstrdup)\b", an_nl):
    line = an_nl.count("\n", 0, m.start()) + 1
    bad.append(f"{AN}:{line}: {m.group(1)}->variable = {m.group(2)}(...) stores "
               f"analyzer memory on the statement's tree; allocate in the "
               f"node's own context (GetMemoryChunkContext)")

# 3c. the analyzer grows a tree node's list in the tree's own memory
an_body_text = an_nl
for fm in re.finditer(r"^(\w+)\s*\(([^;{]*?)\)\s*\{", an_body_text, re.M):
    o = fm.end() - 1
    depth, k = 0, o
    while k < len(an_body_text):
        depth += an_body_text[k] == "{"
        depth -= an_body_text[k] == "}"
        if depth == 0:
            break
        k += 1
    body = an_body_text[o:k]
    avars = {d.group(2) for d in re.finditer(r"\b(CypherAst\w*)\s*\*\s*(\w+)\s*(?=[=;,)\[])",
                                              fm.group(2) + ";" + body)}
    for lm in re.finditer(r"cypher_ast_list_append\s*\(\s*&\s*(\w+)\s*->", body):
        v = lm.group(1)
        last = None
        for am in re.finditer(r"\b%s\s*=(?!=)" % re.escape(v), body[:lm.start()]):
            last = am
        if v not in avars or (last is not None and FRESH.match(body, last.end())):
            continue
        sw = list(re.finditer(r"MemoryContextSwitchTo\s*\(", body[:lm.start()]))
        if sw and body[sw[-1].end():sw[-1].end() + 40].lstrip().startswith("GetMemoryChunkContext"):
            continue
        line = an_body_text.count("\n", 0, o + lm.start()) + 1
        bad.append(f"{AN}:{line}: {fm.group(1)} grows a list of {v}, a node of the "
                   f"statement's tree, in analysis memory; switch to "
                   f"GetMemoryChunkContext({v}) around it")

if bad:
    print("check-planner-ast-strings: the planner or the analyzer writes the "
          "statement's tree, which a subquery's body is planned from again:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-planner-ast-strings: OK")
PY
