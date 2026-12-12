#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-expr-var-length.sh -- a pattern in an expression answers what the
# same MATCH answers: a variable-length one, or one with relationships an
# expression evaluator would not keep distinct, is walked as a MATCH.
#
# THE CLASS
#
# COUNT { }, EXISTS { }, a pattern predicate, size() and a pattern
# comprehension can all contain a variable-length pattern.  A walker
# written by hand for one of them keeps only its own subset of the rules
# a MATCH keeps, and each subset errs differently:
# - a body planned as one hop counts too few (COUNT { (a)-[*]->() }
#   answers less than the same MATCH);
# - a reachability walk between two bound ends can ignore property maps
#   and never return to the source;
# - a fixed *N expansion can turn later undirected hops directed;
# - a recursive CTE can drop *0..'s zero-length row, ignore the
#   relationship map, and walk without the trail rule (no relationship
#   twice in one path), so it never ends on a cycle.
# The one-hop expression evaluators also keep no two relationships
# distinct, and walk a later undirected hop as directed:
# [(a)--()--(c) | c] would walk one edge out and back, and
# COUNT { MATCH (a)--(x), (x)--(c) } would count the same edge twice.
# So any pattern that needs those rules is planned and run as a MATCH.
#
# THE RULE
#
# 1. In cypher_parser.c, every expression built from a pattern tests
#    cypher_pattern_needs_match and gives a pattern that needs one a MATCH
#    query (inner_query = pattern_match_query(...)).  That covers:
#    - each MAKE_AST of a CypherAstExistsSubquery given a pattern (the
#      pattern predicate, size());
#    - the bare body in parse_subquery_body;
#    - the CypherAstPatternComp.
#    The MATCH-only body reads one as a full query.
#    cypher_pattern_needs_match answers yes for a variable-length
#    relationship, and for two or more unless every one is directed with
#    one type, the types all different: in that shape no edge can match
#    two hops, so the one-hop evaluators (the probe that meets a path from
#    both ends, and the comprehension's count read from the store) answer
#    it correctly.
# 2. In cypher_expr.c, subq_evaluate answers inner_query before anything
#    else, and the pattern comprehension's case answers its inner_query
#    (subq_collect_eval) before reading its pattern.  Both guard their
#    one-hop evaluation with cypher_pattern_needs_match.
# 3. cypher_expr.c walks no relationship itself: no WITH RECURSIVE, and a
#    relationship's var_length is read only to decline (negated, or in
#    pattern_comp_native_count's decline).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

bad = []


def strip(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    return s


def functions(t):
    out = []
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end(), 1
        while i < len(t) and depth:
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        out.append((m.group(1), m.start(), i))
    return out


def owner(funcs, pos):
    for n, s, e in funcs:
        if s <= pos < e:
            return n, s, e
    return None, 0, 0


def block_end(t, pos):
    """The end of the innermost brace block holding pos."""
    depth, i = 0, pos
    while i > 0:
        i -= 1
        if t[i] == "}":
            depth += 1
        elif t[i] == "{":
            if depth == 0:
                break
            depth -= 1
    j, depth = i + 1, 1
    while j < len(t) and depth:
        depth += {"{": 1, "}": -1}.get(t[j], 0)
        j += 1
    return j


line = lambda t, pos: t.count("\n", 0, pos) + 1

P = "src/query/cypher/cypher_parser.c"
pt = strip(open(P).read())
pf = functions(pt)

# 1. every expression built from a pattern routes one that needs a MATCH
sites = 0
for m in re.finditer(r"(\w+)\s*=\s*MAKE_AST\(\s*CypherAst(ExistsSubquery|PatternComp)\b", pt):
    var, kind = m.group(1), m.group(2)
    name, fs, fe = owner(pf, m.start())
    rest = pt[m.end():block_end(pt, m.start())]
    if kind == "ExistsSubquery" and not re.search(r"\b" + var + r"->pattern\s*=", rest):
        continue            # given a body by parse_subquery_body, checked below
    sites += 1
    if not re.search(r"cypher_pattern_needs_match\s*\(\s*" + var + r"->pattern\s*\)", rest) or \
            not re.search(r"\b" + var + r"->inner_query\s*=\s*pattern_match_query\s*\(", rest):
        bad.append(f"{P}:{line(pt, m.start())} ({name}): this {kind} is built from a pattern "
                   "without giving one that needs a MATCH its query "
                   "(cypher_pattern_needs_match -> inner_query = pattern_match_query)")
body = next((pt[s:e] for n, s, e in pf if n == "parse_subquery_body"), "")
if not re.search(r"cypher_pattern_needs_match\s*\(\s*sub->pattern\s*\)[^;]*;?\s*"
                 r"sub->inner_query\s*=\s*pattern_match_query\s*\(", body, re.S):
    bad.append(f"{P}: parse_subquery_body's bare pattern body does not get a MATCH query "
               "when it needs one")
if not re.search(r"cypher_pattern_needs_match\s*\(.{0,60}?first\.items", body, re.S):
    bad.append(f"{P}: parse_subquery_body keeps a MATCH-only body that needs a MATCH instead "
               "of reading it as a full query")
if sites < 3:
    bad.append(f"{P}: expected the pattern predicate, size() and the pattern comprehension "
               f"to be built from a pattern ({sites} found)")
needs = next((pt[s:e] for n, s, e in pf if n == "cypher_pattern_needs_match"), "")
for pat, what in ((r"->var_length", "a variable-length relationship"),
                  (r"CYP_REL_BOTH", "an undirected relationship"),
                  (r"types\.count\s*!=\s*1", "a relationship without one type"),
                  (r"strcmp\s*\(", "two relationships of one type")):
    if not re.search(pat, needs):
        bad.append(f"{P}: cypher_pattern_needs_match no longer sends {what} to a MATCH")

# 2. the evaluators answer the query first, and guard the one-hop paths
X = "src/query/cypher/cypher_expr.c"
xt = strip(open(X).read())
xf = functions(xt)
sub = next((xt[s:e] for n, s, e in xf if n == "subq_evaluate"), None)
if sub is None:
    bad.append(f"{X}: subq_evaluate not found")
else:
    first_if = re.search(r"\bif\s*\(", sub)
    if not first_if or not sub[first_if.start():].startswith("if (sub->inner_query != NULL)"):
        bad.append(f"{X}: subq_evaluate does not answer inner_query before anything else")
    if "subq_body_needs_match(sub)" not in sub:
        bad.append(f"{X}: subq_evaluate does not guard its one-hop SQL with subq_body_needs_match")
helper = next((xt[s:e] for n, s, e in xf if n == "subq_body_needs_match"), "")
if helper.count("cypher_pattern_needs_match(") < 2:
    bad.append(f"{X}: subq_body_needs_match does not test the pattern and every MATCH clause")
pc = xt.find("case CYP_AST_PATTERN_COMP:")
if pc < 0:
    bad.append(f"{X}: the pattern comprehension's case not found")
else:
    q = xt.find("if (pc->inner_query != NULL)", pc)
    pat = xt.find("pc->pattern", pc)
    if q < 0 or q > pat or "subq_collect_eval(pc->inner_query" not in xt[q:q + 300]:
        bad.append(f"{X}: the pattern comprehension does not answer its inner_query "
                   "(subq_collect_eval) before reading its pattern")
    if "cypher_pattern_needs_match(pc->pattern)" not in xt[pc:pc + 4000]:
        bad.append(f"{X}: the pattern comprehension does not guard its one-hop evaluation "
                   "with cypher_pattern_needs_match")

# 3. no relationship walk of its own
for m in re.finditer(r"WITH\s+RECURSIVE", xt, re.I):
    bad.append(f"{X}:{line(xt, m.start())}: a recursive walk in the expression evaluator")
DECLINES = {"pattern_comp_native_count"}
for m in re.finditer(r"->\s*var_length\b", xt):
    name, fs, fe = owner(xf, m.start())
    pre = xt[max(fs, m.start() - 60):m.start()]
    post = xt[m.end():m.end() + 400]
    if "!" in pre[-40:] and re.search(r"!\s*\(?\s*\(?\s*[\w>()\s*-]*$",
                                      pre.split("&&")[-1].split("||")[-1]):
        continue
    if name in DECLINES:
        continue
    if re.search(r"ereport\s*\(\s*ERROR", post):
        continue
    bad.append(f"{X}:{line(xt, m.start())} ({name}): reads a relationship's var_length to "
               "walk it; plan a MATCH (pattern_match_query) instead")

if bad:
    print("check-expr-var-length: an expression pattern is walked other than as a MATCH:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-expr-var-length: OK ({sites} pattern sites route to a MATCH)")
PY
