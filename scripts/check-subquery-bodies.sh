#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-subquery-bodies.sh — EXISTS { } and COUNT { } take a full query
# body through one parser, and answer its rows.
#
# THE CLASS
#
# A brace parser of each keyword's own accepts only part of the grammar
# and answers some bodies wrongly: a body starting with UNWIND, WITH,
# RETURN or CALL, a UNION, or a COUNT with a RETURN becomes a syntax
# error, and a RETURN dropped unread makes
# `EXISTS { MATCH (n:None) RETURN count(*) }` answer false where the
# aggregate's one row makes it true.  So one parser reads every body.
#
# WHAT IT FLAGS
#
#   1. The EXISTS { or COUNT { branch parsing its braces other than
#      through parse_subquery_body.
#   2. Code other than parse_subquery_body filling an EXISTS/COUNT node's
#      match_clauses, or setting its inner_query -- but to the read-only
#      MATCH ... RETURN true pattern_match_query builds for a pattern
#      predicate or size() that needs a MATCH (check-expr-var-length).
#   3. The full-body path not parsing a whole query (parse_query), not
#      refusing an updating clause (CREATE, MERGE, DELETE, SET, REMOVE,
#      FOREACH, a CALL { } body's), or not closing a part that ends
#      without RETURN.
#   4. return_keeps_match_rows admitting paging, a filter, COUNT's
#      DISTINCT, or an item that is not a name, property read, literal or
#      parameter: the MATCH-only form answers one row per MATCH row only.
#   5. The evaluator not answering a full body's rows: COUNT its row
#      count, EXISTS whether it is above 0.
#   6. COLLECT { }'s body not checked right after it is parsed
#      (check_collect_body), or that check not refusing an updating
#      clause (through body_updating_clause), a part that ends other than
#      in a RETURN (RETURN * and FINISH included), or a width other than
#      one column, parts of different widths first: an updating COLLECT
#      body would write once per outer row, and two columns would answer
#      the first.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"),
                 src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(text):
    out = {}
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
        out[m.group(1)] = (m.start(), text[m.end():i])
    return out

bad = []
PA = "src/query/cypher/cypher_parser.c"
pa = strip_comments(open(PA, encoding="utf-8").read())
fns = functions(pa)

# 1. both keywords go through the one body parser
eos = fns.get("parse_exists_or_scalar")
if eos is None or not re.search(
        r"parser_expect\s*\(\s*p\s*,\s*CYP_TOK_LBRACE\s*\).*?parse_subquery_body\s*\(\s*p\s*,\s*\w+\s*,\s*\w+\s*,\s*false\s*\)",
        eos[1], re.S):
    bad.append(f"{PA}: EXISTS {{ }} does not parse its body through "
               f"parse_subquery_body(..., false)")
if not re.search(r"pg_strcasecmp\s*\(\s*name\s*,\s*\"count\"\s*\)\s*==\s*0\s*&&\s*"
                 r"parser_check\s*\(\s*p\s*,\s*CYP_TOK_LBRACE\s*\).*?"
                 r"parse_subquery_body\s*\(\s*p\s*,\s*\w+\s*,\s*\w+\s*,\s*true\s*\)", pa, re.S):
    bad.append(f"{PA}: COUNT {{ }} does not parse its body through "
               f"parse_subquery_body(..., true)")

# 2. nothing else fills an EXISTS/COUNT body
body_fn = fns.get("parse_subquery_body")
if body_fn is None:
    bad.append(f"{PA}: parse_subquery_body is missing")
for name, (start, body) in fns.items():
    if name == "parse_subquery_body":
        continue
    for m in re.finditer(r"cypher_ast_list_append\s*\(\s*&\s*\w+->match_clauses", body):
        bad.append(f"{PA}: {name} fills an EXISTS/COUNT body's match_clauses; "
                   f"only parse_subquery_body may")
    # an inner query given to a variable whose nearest declaration above
    # is an ExistsSubquery (one function may reuse a name for COLLECT's)
    for m in re.finditer(r"\b(\w+)\s*->\s*inner_query\s*=(?!=)\s*([^;]+);", body):
        if m.group(2).strip() == "NULL" or \
                m.group(2).strip().startswith("pattern_match_query("):
            continue
        decls = list(re.finditer(r"(\w+)\s*\*\s*" + re.escape(m.group(1)) + r"\s*[;=]",
                                 body[:m.start()]))
        if decls and decls[-1].group(1) == "CypherAstExistsSubquery":
            bad.append(f"{PA}: {name} sets an EXISTS/COUNT inner_query; "
                       f"only parse_subquery_body may")

if body_fn is not None:
    b = body_fn[1]
    # 3. the full body: a whole query, read-only, every part answering rows
    if not re.search(r"\bparse_query\s*\(\s*p\s*\)", b):
        bad.append(f"{PA}: parse_subquery_body does not parse a full body "
                   f"with parse_query")
    if not re.search(r"body_updating_clause\s*\(\s*\w+\s*\)", b) or \
       "InvalidClauseComposition" not in b:
        bad.append(f"{PA}: parse_subquery_body does not refuse an updating "
                   f"clause (InvalidClauseComposition)")
    if not re.search(r"make_return_true\s*\(", b):
        bad.append(f"{PA}: parse_subquery_body does not close a part that "
                   f"ends without RETURN")
    # the MATCH-only form: only at the brace, or past a RETURN that keeps
    # the MATCH rows
    if not re.search(r"return_keeps_match_rows\s*\(\s*\(CypherAstReturn\s*\*\)\s*\w+\s*,\s*is_count\s*\)", b):
        bad.append(f"{PA}: the MATCH-only form is kept past a RETURN without "
                   f"return_keeps_match_rows(..., is_count)")
upd = fns.get("body_updating_clause")
if upd is None:
    bad.append(f"{PA}: body_updating_clause is missing")
else:
    for tag in ("CREATE", "MERGE", "DELETE", "SET", "REMOVE", "FOREACH"):
        if not re.search(r"case\s+CYP_AST_" + tag + r"\s*:", upd[1]):
            bad.append(f"{PA}: body_updating_clause lets {tag} through")
    if not re.search(r"case\s+CYP_AST_CALL_SUBQUERY\s*:.*?body_updating_clause\s*\(", upd[1], re.S):
        bad.append(f"{PA}: body_updating_clause does not look inside a CALL {{ }} body")

# 4. the RETURN the MATCH-only form may keep
keep = fns.get("return_keeps_match_rows")
if keep is None:
    bad.append(f"{PA}: return_keeps_match_rows is missing")
else:
    k = keep[1]
    for field in ("skip_expr", "limit_expr", "where", "is_finish"):
        if not re.search(r"ret->" + field + r"\b", k):
            bad.append(f"{PA}: return_keeps_match_rows does not refuse "
                       f"ret->{field}")
    if not re.search(r"is_count\s*&&\s*ret->distinct", k):
        bad.append(f"{PA}: return_keeps_match_rows keeps COUNT's DISTINCT")
    allowed = set(re.findall(r"case\s+(CYP_AST_\w+)\s*:", k))
    extra = allowed - {"CYP_AST_IDENT", "CYP_AST_PARAM", "CYP_AST_LITERAL_INT",
                       "CYP_AST_LITERAL_FLOAT", "CYP_AST_LITERAL_STRING",
                       "CYP_AST_LITERAL_BOOL", "CYP_AST_LITERAL_NULL"}
    if extra:
        bad.append(f"{PA}: return_keeps_match_rows admits {', '.join(sorted(extra))}, "
                   f"which may not keep one row per MATCH row")

# 5. the evaluator answers a full body's rows
EX = "src/query/cypher/cypher_expr.c"
ex = strip_comments(open(EX, encoding="utf-8").read())
sv = functions(ex).get("subq_evaluate")
if sv is None or not re.search(
        r"if\s*\(\s*sub->inner_query\s*!=\s*NULL\s*\).*?"
        r"if\s*\(\s*is_count\s*\)\s*return\s+cypher_make_jsonb_int\s*\(\s*row_count\s*\)\s*;\s*"
        r"return\s+cypher_make_jsonb_bool\s*\(\s*row_count\s*>\s*0\s*\)", sv[1], re.S):
    bad.append(f"{EX}: subq_evaluate does not answer a full body's rows "
               f"(COUNT: row_count, EXISTS: row_count > 0)")

# 6. the COLLECT body: read-only, one column
if not re.search(r"csub->inner_query\s*=\s*parse_query\s*\(\s*p\s*\)\s*;\s*"
                 r"p->clause_depth--\s*;\s*if\s*\(\s*p->had_error\s*\)\s*return\s+NULL\s*;\s*"
                 r"if\s*\(\s*!\s*check_collect_body\s*\(\s*p\s*,\s*csub->inner_query\s*\)\s*\)", pa):
    bad.append(f"{PA}: COLLECT {{ }} does not check its body (check_collect_body) "
               f"right after parsing it")
cc = fns.get("check_collect_body")
if cc is None:
    bad.append(f"{PA}: check_collect_body is missing")
else:
    c = cc[1]
    if not re.search(r"if\s*\(\s*body_updating_clause\s*\(\s*query\s*\)\s*!=\s*NULL\s*\)", c) or \
       "InvalidClauseComposition" not in c:
        bad.append(f"{PA}: check_collect_body does not refuse an updating clause "
                   f"through body_updating_clause")
    for need, what in (
            (r"last->tag\s*==\s*CYP_AST_RETURN", "a part ending other than in RETURN"),
            (r"!\s*\(\(CypherAstReturn\s*\*\)\s*last\)->return_star", "RETURN *"),
            (r"!\s*\(\(CypherAstReturn\s*\*\)\s*last\)->is_finish", "FINISH"),
            (r"width\s*!=\s*width0", "parts of different widths"),
            (r"if\s*\(\s*width0\s*!=\s*1\s*\)", "a width other than one column")):
        if not re.search(need, c):
            bad.append(f"{PA}: check_collect_body lets {what} through")
    if "single return column" not in c:
        bad.append(f"{PA}: check_collect_body does not refuse with Neo4j's "
                   f"message (a single return column)")

if bad:
    print("check-subquery-bodies: an EXISTS/COUNT/COLLECT body could parse or "
          "answer other than as a full, read-only query:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-subquery-bodies: OK")
PY
