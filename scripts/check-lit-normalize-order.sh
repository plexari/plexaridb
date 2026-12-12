#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-lit-normalize-order.sh — the literal walker rewrites the tree
# only after the walk, and only when every literal it would replace got
# a binding.
#
# THE CLASS
#
# Literal normalization replaces eligible literals with PARAM nodes named
# `$_pdb_lit_N` and binds their values into the statement's parameters;
# the walker binds at most MAX_LIT_BINDINGS of them and, past that, binds
# none.  Rewriting the tree literal by literal during the walk would let a
# statement with more eligible literals than the cap reach the planner
# with the first MAX_LIT_BINDINGS literals replaced and no binding behind
# any of them: a Filter fails on `$_pdb_lit_0`, and a pushed-down
# comparison, which the planner strips from the Filter on the promise that
# a reserved name is always bound, falls open in the SQL emitter, so the
# statement reads, or writes, every node of the label.  The cached plan
# keeps the half-rewritten tree, so the same text fails again with
# normalization off.  Any rewrite done before the cap is known has this
# hazard.
#
# WHAT IT FLAGS (src/query/cypher/cypher_query.c)
#
# - a CypherAstParam minted anywhere but cypher_lit_splice_params, or a
#   walker (cypher_lit_walk_*, cypher_lit_bind) naming CypherAstParam:
#   the walk records slots, it does not rewrite them;
# - cypher_lit_splice_params called other than once, from
#   cypher_collect_normalize_literals, after the last walker call there,
#   on the branch that runs only when the walk did not overflow (whose
#   other branch clears the bindings);
# - a reserved-name PARAM minted under src/query outside this file (the
#   parser mints the caller's own `$name` parameters, which is allowed).
#
# Exit 0 when clean, 1 with the offending lines otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os, re, sys

QU = "src/query/cypher/cypher_query.c"
PARSER = "src/query/cypher/cypher_parser.c"

def strip_comments(text):
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  text, flags=re.S)

src = strip_comments(open(QU, encoding="utf-8").read())

def bodies(text):
    """Yield (name, start, end) for every top-level function definition."""
    for m in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)\(", text, re.M):
        brace = text.find("{", m.end())
        semi = text.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue
        depth = 0
        for j in range(brace, len(text)):
            if text[j] == "{":
                depth += 1
            elif text[j] == "}":
                depth -= 1
                if depth == 0:
                    yield m.group(1), brace, j + 1
                    break

funcs = {name: (s, e) for name, s, e in bodies(src)}
bad = []

def line_of(pos):
    return src.count("\n", 0, pos) + 1

def owner(pos):
    for name, (s, e) in funcs.items():
        if s <= pos < e:
            return name
    return None

for m in re.finditer(r"MAKE_AST\(\s*CypherAstParam\b", src):
    if owner(m.start()) != "cypher_lit_splice_params":
        bad.append(f"{QU}:{line_of(m.start())}: a PARAM node minted in "
                   f"{owner(m.start()) or 'file scope'}, not in "
                   f"cypher_lit_splice_params")

if "cypher_lit_splice_params" not in funcs:
    bad.append(f"{QU}: cypher_lit_splice_params not found -- the tree is "
               f"rewritten during the walk")

for name, (s, e) in funcs.items():
    if (name.startswith("cypher_lit_walk") or name == "cypher_lit_bind") \
            and "CypherAstParam" in src[s:e]:
        bad.append(f"{QU}:{line_of(s)}: {name} names CypherAstParam; the "
                   f"walk records, the splice rewrites")

calls = [m.start() for m in re.finditer(r"\bcypher_lit_splice_params\(", src)
         if owner(m.start()) is not None]
driver = funcs.get("cypher_collect_normalize_literals")
if driver is None:
    bad.append(f"{QU}: cypher_collect_normalize_literals not found")
elif len(calls) != 1 or owner(calls[0]) != "cypher_collect_normalize_literals":
    where = ", ".join(f"{owner(c)}:{line_of(c)}" for c in calls) or "nowhere"
    bad.append(f"{QU}: cypher_lit_splice_params must be called once, from "
               f"cypher_collect_normalize_literals (called from {where})")
else:
    ds, de = driver
    walks = [m.end() for m in re.finditer(r"\bcypher_lit_walk_\w+\(",
                                          src[ds:de])]
    tail_start = ds + (max(walks) if walks else 0)
    if calls[0] < tail_start:
        bad.append(f"{QU}:{line_of(calls[0])}: cypher_lit_splice_params runs "
                   f"before the walk is done")
    tail = src[tail_start:de]
    if not re.search(r"if\s*\(\s*out->overflow\s*\)\s*out->count\s*=\s*0\s*;"
                     r"\s*else\s+if\s*\(\s*out->mutate\s*\)\s*"
                     r"cypher_lit_splice_params\(\s*out\s*\)", tail):
        bad.append(f"{QU}:{line_of(calls[0])}: the splice is not on the branch "
                   f"that runs only without overflow (if (out->overflow) "
                   f"out->count = 0; else if (out->mutate) "
                   f"cypher_lit_splice_params(out);)")

for root, _, files in os.walk("src/query"):
    for f in files:
        if not f.endswith(".c"):
            continue
        path = os.path.join(root, f)
        if path in (QU, PARSER):
            continue
        text = strip_comments(open(path, encoding="utf-8",
                                   errors="replace").read())
        for m in re.finditer(r"MAKE_AST\(\s*CypherAstParam\b", text):
            bad.append(f"{path}:{text.count(chr(10), 0, m.start()) + 1}: a "
                       f"PARAM node minted outside the parser and the "
                       f"literal splice")

if bad:
    print("check-lit-normalize-order: the literal walker may rewrite the tree "
          "before the cap is known:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-lit-normalize-order: OK (the tree is rewritten after the walk, "
      "only when every literal is bound)")
PY
