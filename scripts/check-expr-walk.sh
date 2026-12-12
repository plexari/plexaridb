#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-expr-walk.sh -- one walk of an expression's children, and every
# aggregate search goes through it.
#
# THE CLASS
#
# The analyzer's aggregate detector, its implicit-grouping check and the
# executor's two aggregate finders all walk an expression's children.
# Walks written separately, each with its own switch over its own subset
# of node kinds, disagree: a grouping check that looks only through
# operators answers null for toString(x) + toString(count(*)) with x not
# grouped, instead of raising AmbiguousAggregationExpression; a detector
# that skips subscripts, slices and CASE conditions refuses collect(x)[0]
# as an aggregate in scalar context, and a finder that skips them misses
# an aggregate the detector saw.  Two copies of the aggregate function
# names drift apart the same way.
#
# THE RULE
#
#   1. cypher_ast_expr_children (cypher_analyze.c) has a case for every
#      CypherNodeTag in cypher_ast.h, and no default: a node kind added to
#      the AST is placed in the walk;
#   2. a function in src/query that tests a name against the aggregate list
#      (is_agg_func_name / exec_is_agg_func_name) and walks expressions
#      reaches the children through cypher_ast_expr_children -- it has no
#      `case CYP_AST_` arm of its own -- unless EXEMPT names it with the
#      reason;
#   3. the aggregate function names are listed once in src/query.
#   4. the rewrite of an expression (rewrite_node, behind
#      cypher_ast_expr_rewrite) and the comparison of two
#      (cypher_ast_expr_equal) also have a case for every CypherNodeTag and
#      no default, so a node kind added to the AST is placed in both.  The
#      rule holds the switch exhaustive; what each arm does is the regress
#      tests' (plexaridb_cypher_sort_types, plexaridb_cypher_var_scope);
#   5. outside the functions that build a column's name, nothing in
#      src/query calls cypher_ast_expr_to_text: matching two expressions by
#      their text takes `(a + b) * c` for `a + b * c` and one comprehension
#      for another, since the text drops parentheses and abbreviates
#      comprehensions.
#
# Every rule reads the C sources with comments, string and character
# literals blanked, so a name in a comment or a message neither satisfies
# nor breaks a rule.
#
# The decisions taken on an aggregate item (its DISTINCT, its count(*),
# its parameters, a planner proof that removes duplicate rows under it)
# read the aggregate call through the same walk (find_nested_agg_func,
# cypher_find_aggregates), never the item's top node, which a wrapper
# such as toString(count(*)) or coalesce(sum(x), 0) makes a different
# call.  This check does not hold that half; the regress test
# plexaridb_cypher_case_agg does, by running every aggregate bare and
# under a call, a subscript and a CASE, grouped and ungrouped, in one
# WITH, with the next clause requiring the results equal.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys

# Functions that test aggregate names and switch on node kinds for a reason
# other than finding aggregates: name -> why.
EXEMPT = {
    "analyze_expr_node": "the analyzer's walk of every expression node; at a "
                         "function call it checks where an aggregate may stand "
                         "(scalar context, nested aggregates), it finds none",
}

AGG_CORE = {"count", "sum", "avg", "min", "max", "collect", "stdev", "stdevp",
            "percentiledisc", "percentilecont"}

bad = []
hdr = open("src/query/cypher/cypher_ast.h").read()
m = re.search(r"typedef enum(?:\s+CypherNodeTag)?\s*\{(.*?)\}\s*CypherNodeTag;", hdr, re.S)
if not m:
    bad.append("cypher_ast.h: no CypherNodeTag enum found")
    tags = []
else:
    body = re.sub(r"/\*.*?\*/", "", m.group(1), flags=re.S)
    tags = re.findall(r"\b(CYP_AST_[A-Z0-9_]+)\b", body)


def blank(text):
    """Comments, string and character literals and preprocessor lines
    replaced by spaces, newlines kept."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(c + re.sub(r"[^\n]", " ", text[i + 1:j - 1]) + c)
            i = j
        else:
            out.append(c)
            i += 1
    # Preprocessor lines (with their continuations) are blanked too: an
    # #if inside a parameter list would otherwise end the header.
    return re.sub(r"(?m)^[ \t]*#(?:[^\n]*\\\n)*[^\n]*",
                  lambda m: re.sub(r"[^\n]", " ", m.group(0)), "".join(out))


def blocks(text):
    """(name, start, end) of each top-level function body, found by brace
    depth: one-line definitions and any brace style included."""
    i, n, head_start = 0, len(text), 0
    while i < n:
        c = text[i]
        if c in ";}":
            head_start = i + 1
        elif c == "{":
            depth, k = 1, i + 1
            while k < n and depth:
                depth += {"{": 1, "}": -1}.get(text[k], 0)
                k += 1
            m = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*\([^;{}]*\)\s*$", text[head_start:i])
            yield (m.group(1) if m else None), i, k
            i = k
            head_start = k
            continue
        i += 1


def functions(path):
    src = blank(open(path, errors="replace").read())
    out = {}
    for fm in re.finditer(r"^(?:static\s+)?[A-Za-z_][\w\s\*]*?\b([a-z_][a-z0-9_]*)\s*\(([^;{]*?)\)\s*\n\{",
                          src, re.M | re.S):
        i, depth = fm.end(), 1
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        out[fm.group(1)] = src[fm.end():i]
    return out


an = functions("src/query/cypher/cypher_analyze.c")
walk = an.get("cypher_ast_expr_children")
if walk is None:
    bad.append("cypher_analyze.c: no cypher_ast_expr_children")
else:
    cases = set(re.findall(r"\bcase\s+(CYP_AST_[A-Z0-9_]+)\s*:", walk))
    for t in tags:
        if t not in cases:
            bad.append(f"cypher_ast_expr_children: no case for {t} (place it: a child walk, a leaf, "
                       "a subquery or not an expression)")
    if re.search(r"\bdefault\s*:", walk):
        bad.append("cypher_ast_expr_children: a default arm hides a node kind added later")

for fname in ("rewrite_node", "cypher_ast_expr_equal"):
    body = an.get(fname)
    if body is None:
        bad.append(f"cypher_analyze.c: no {fname}")
        continue
    cases = set(re.findall(r"\bcase\s+(CYP_AST_[A-Z0-9_]+)\s*:", body))
    for t in tags:
        if t not in cases:
            bad.append(f"{fname}: no case for {t} (place it: a child walk, a leaf, "
                       "a subquery or not an expression)")
    if re.search(r"\bdefault\s*:", body):
        bad.append(f"{fname}: a default arm hides a node kind added later")

TEXT_USERS = {"cypher_ast_expr_to_text", "ast_expr_append", "cypher_return_item_column"}
for f in sorted(glob.glob("src/query/**/*.c", recursive=True)):
    text = blank(open(f, errors="replace").read())
    spans = list(blocks(text))
    for m in re.finditer(r"\bcypher_ast_expr_to_text\s*\(", text):
        owner = next((nm for nm, s0, e0 in spans if s0 <= m.start() < e0), "")
        if owner in TEXT_USERS:
            continue
        if owner == "" and re.match(r"\s*\([^;{}]*\)\s*[;{]", text[m.end() - 1:]):
            continue    # a declaration or the definition's own header
        bad.append(f"{f}: {owner or 'code outside a function'} reads an expression's text: "
                   "compare expressions with cypher_ast_expr_equal; the text only names a column")

for f in sorted(glob.glob("src/query/**/*.c", recursive=True)):
    for name, body in functions(f).items():
        if name in ("cypher_ast_expr_children", "is_agg_func_name", "exec_is_agg_func_name"):
            continue
        if not re.search(r"\b(?:exec_)?is_agg_func_name\s*\(", body):
            continue
        if re.search(r"\bcase\s+CYP_AST_[A-Z0-9_]+\s*:", body) and name not in EXEMPT:
            bad.append(f"{f}: {name} tests aggregate names and walks node kinds with its own switch: "
                       "reach the children through cypher_ast_expr_children")
for name in sorted(EXEMPT):
    if not any(name in functions(f) for f in glob.glob("src/query/**/*.c", recursive=True)):
        bad.append(f"EXEMPT: {name} is no function in src/query: drop the stale entry")

lists = []
for f in sorted(glob.glob("src/query/**/*.c", recursive=True)):
    src = open(f, errors="replace").read()
    for lm in re.finditer(r"static\s+const\s+char\s*\*\s*(\w+)\s*\[\]\s*=\s*\{([^}]*)\}", src):
        # a list of aggregate names alone (the builtin list names every
        # function: it #includes the rest)
        names = re.findall(r'"([^"]+)"', lm.group(2))
        if "#include" in lm.group(2) or '"percentilecont"' not in lm.group(2):
            continue
        if all(n in AGG_CORE or n.startswith("apoc.agg.") for n in names):
            lists.append(f"{f}:{lm.group(1)}")
if len(lists) != 1:
    bad.append("the aggregate function names are listed " + str(len(lists)) + " times (" +
               ", ".join(lists) + "): keep one")

if bad:
    print("check-expr-walk: an expression walk can skip a node kind:")
    print("\n".join("  " + b for b in bad))
    sys.exit(1)
print(f"check-expr-walk: cypher_ast_expr_children, the rewrite and the comparison place all "
      f"{len(tags)} node kinds; every aggregate search walks through it ({len(EXEMPT)} reviewed); "
      f"one aggregate-name list; expression text only names columns")
PY
