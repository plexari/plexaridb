#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-admin-clauses.sh — an administration or schema command is accepted
# only as a statement's single clause.
#
# THE CLASS
#
# A parser that reads every clause in one loop lets an administration or
# schema command combine with any other clause: CREATE DATABASE x RETURN 1
# would create the graph and answer 1, MATCH (n) DROP INDEX x and RETURN 1
# UNION DROP INDEX x would run the drop, and SHOW INDEXES RETURN 1 would
# answer 1.  Neo4j refuses each with a syntax error, and such a statement
# has no defined order or transaction shape.
#
# The parser refuses them in parse_clause(), which wraps the clause
# dispatch (parse_clause_inner) and refuses a command admin_clause_name()
# names unless it is the statement's only clause.  A command the parser
# learns to build without being named there would combine again.
#
# WHAT IT FLAGS
#
#   - admin_clause_name() missing, or a parse_clause() that does not call
#     parse_clause_inner() and admin_clause_name(); any other caller of
#     parse_clause_inner() (it would skip the rule)
#   - a case of parse_clause_inner()'s dispatch this check does not
#     classify (a new clause keyword is a query clause or an admin branch;
#     list it below)
#   - a clause tag the admin branches build (CREATE's CONSTRAINT, INDEX,
#     DATABASE and PROCEDURE forms, DROP, SHOW, TERMINATE, ANALYZE, and the
#     parse_create_*, parse_drop_*, parse_show*, parse_terminate_* functions
#     they call) that admin_clause_name() does not name, and a name for a
#     tag no admin branch builds
#
# SHOW ... YIELD / WHERE builds a CALL instead, allowed only while
# parse_show_query refuses a clause before it and parse_single_query any
# clause but RETURN after it.
#
# A USE may precede a command, as in Neo4j 5: it names the graph the
# command runs in.  The check holds that exception to its shape -- one USE,
# the statement's first top-level clause, directly before the command, and
# never before a database command (CREATE, DROP, SHOW DATABASE[S]), in
# parse_clause() and parse_show_query() alike.
#
# KNOWN LIMITS: an admin command built by a function outside those name
# patterns is seen only if its tag is built in the branch itself.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

PARSER = "src/query/cypher/cypher_parser.c"

# parse_clause_inner() cases that start a clause reading or writing the
# graph, and those whose branches build administration commands.
QUERY_CASES = {
    "MATCH", "OPTIONAL", "RETURN", "FINISH", "WHEN", "WITH", "LET",
    "MERGE", "DELETE", "DETACH", "SET", "REMOVE", "UNWIND", "FOR", "LOAD",
    "CALL", "FOREACH", "WHERE", "FILTER", "USE",
}
ADMIN_CASES = {"CREATE", "DROP", "SHOW", "IDENT"}   # CREATE: all but parse_create
ADMIN_CALLEE = re.compile(r"parse_(?:show\w*|create_\w+|drop_\w+|terminate_\w+)$")


def skip_literal(text, i):
    j = i + 1
    while j < len(text) and text[j] != text[i] and text[j] != "\n":
        j += 2 if text[j] == "\\" else 1
    return j + 1


def balanced(text, i, open_ch, close_ch):
    depth = 0
    while i < len(text):
        if text[i] in "\"'":
            i = skip_literal(text, i)
            continue
        if text[i] == open_ch:
            depth += 1
        elif text[i] == close_ch:
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return len(text)


def strip_comments(src):
    out, i = [], 0
    while i < len(src):
        if src[i] in "\"'":
            j = skip_literal(src, i)
            out.append(src[i:j])
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = len(src) if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = len(src) if j < 0 else j
            out.append(" " * (j - i))
        else:
            j = i + 1
            out.append(src[i])
        i = j
    return "".join(out)


def functions(src):
    """name -> body of each function defined at file level."""
    out, i, head = {}, 0, 0
    while i < len(src):
        if src[i] in "\"'":
            i = skip_literal(src, i)
            continue
        if src[i] == "{":
            end = balanced(src, i, "{", "}")
            m = re.search(r"(\w+)\s*\(([^()]*(?:\([^()]*\)[^()]*)*)\)\s*$",
                          src[head:i])
            if m and not src[head:m.start()].rstrip().endswith("="):
                out[m.group(1)] = src[i:end]
            i = head = end
            continue
        if src[i] in ";}" or (src[i] == "\n" and src[head:i].lstrip().startswith("#")):
            head = i + 1
        i += 1
    return out


src = strip_comments(open(PARSER, encoding="utf-8").read())
fns = functions(src)
bad = []

names = fns.get("admin_clause_name")
inner = fns.get("parse_clause_inner")
wrapper = fns.get("parse_clause")
if names is None or inner is None or wrapper is None:
    print(f"check-admin-clauses: {PARSER} lacks admin_clause_name(), "
          "parse_clause() or parse_clause_inner() -- the rule has nothing to "
          "read; update this check")
    sys.exit(1)
named = set(re.findall(r"case\s+(CYP_AST_\w+)\s*:", names))

if not re.search(r"\bparse_clause_inner\s*\(", wrapper):
    bad.append("parse_clause() does not call parse_clause_inner()")
if not re.search(r"\badmin_clause_name\s*\(", wrapper):
    bad.append("parse_clause() does not ask admin_clause_name() of the "
               "clause it parsed")
for fname, body in fns.items():
    if fname != "parse_clause" and re.search(r"\bparse_clause_inner\s*\(", body):
        bad.append(f"{fname}() calls parse_clause_inner() -- its clauses "
                   f"skip the one-clause rule; call parse_clause()")

# split parse_clause_inner()'s top switch into case bodies
sw = re.search(r"switch\s*\(\s*type\s*\)\s*\{", inner)
if not sw:
    print("check-admin-clauses: parse_clause_inner() has no switch (type); "
          "update this check")
    sys.exit(1)
sw_body = inner[sw.end():balanced(inner, sw.end() - 1, "{", "}") - 1]
depth, i, marks = 0, 0, []
while i < len(sw_body):
    if sw_body[i] in "\"'":
        i = skip_literal(sw_body, i)
        continue
    if sw_body[i] == "{":
        depth += 1
    elif sw_body[i] == "}":
        depth -= 1
    elif depth == 0:
        m = re.match(r"case\s+CYP_TOK_(\w+)\s*:|default\s*:", sw_body[i:])
        if m and (i == 0 or not (sw_body[i - 1].isalnum() or sw_body[i - 1] == "_")):
            marks.append((i, m.group(1) or "default", i + m.end()))
            i += m.end()
            continue
    i += 1
cases = {}
for k, (start, tok, body_start) in enumerate(marks):
    end = marks[k + 1][0] if k + 1 < len(marks) else len(sw_body)
    cases[tok] = sw_body[body_start:end]

for tok in cases:
    if tok != "default" and tok not in QUERY_CASES | ADMIN_CASES:
        bad.append(f"parse_clause_inner() dispatches CYP_TOK_{tok}, which "
                   f"this check does not classify -- list it as a query "
                   f"clause or an admin branch")


def built_tags(text, seen):
    """Clause tags text returns: a node it makes with MAKE_AST, or what an
    admin parse function it returns from returns."""
    tags = set()
    returned = re.findall(r"return\s*\(\s*CypherAstNode\s*\*\s*\)\s*(\w+)\s*;", text)
    returned += re.findall(r"return\s+(\w+)\s*;", text)
    callees = re.findall(r"return\s+(parse_\w+)\s*\(", text)
    for var in set(returned):
        tags |= set(re.findall(r"\b%s\s*=\s*MAKE_AST\s*\(\s*\w+\s*,\s*(CYP_AST_\w+)"
                               % re.escape(var), text))
        callees += re.findall(r"\b%s\s*=\s*(parse_\w+)\s*\(" % re.escape(var), text)
    for callee in callees:
        if callee in seen or not ADMIN_CALLEE.match(callee) or callee not in fns:
            continue
        seen.add(callee)
        tags |= built_tags(fns[callee], seen)
    return tags


built = set()
for tok in ADMIN_CASES:
    if tok in cases:
        built |= built_tags(cases[tok], set())

# SHOW ... YIELD / WHERE builds a procedure CALL (parse_show_query), held
# to the whole statement by its own checks: nothing before it
# (top_clauses, clause_depth) and only a RETURN after it (show_query in
# parse_single_query).
show_q = fns.get("parse_show_query", "")
single = fns.get("parse_single_query", "")
if ("CYP_AST_CALL" in built and "p->top_clauses > 0" in show_q and
        "p->clause_depth > 0" in show_q and "p->show_query = true" in show_q and
        "after_show && clause->tag != CYP_AST_RETURN" in single):
    built.discard("CYP_AST_CALL")
# The USE exception: top_use is set only for a first top-level USE, the
# command must follow it directly, and the database commands stay refused.
db_cmds = fns.get("admin_is_database_command")
if (len(re.findall(r"\btop_use\s*=\s*true", src)) != 1 or
        "if (before == 0 && clause->tag == CYP_AST_USE_GRAPH)" not in wrapper):
    bad.append("parse_clause() sets top_use other than for the statement's "
               "first top-level clause being a USE")
if ("if (p->clause_depth == 0 && before == 1 && p->top_use)" not in wrapper or
        not re.search(r"admin_is_database_command\s*\(\s*clause->tag\s*\)", wrapper)):
    bad.append("parse_clause()'s USE exception is not exactly one USE first, "
               "directly before the command, with the database commands refused")
if db_cmds is None or set(re.findall(r"CYP_AST_\w+", db_cmds)) != {
        "CYP_AST_CREATE_DATABASE", "CYP_AST_DROP_DATABASE", "CYP_AST_SHOW_DATABASES"}:
    bad.append("admin_is_database_command() does not name exactly CREATE, "
               "DROP and SHOW DATABASE")
if ("p->clause_depth == 0 && p->top_clauses == 1 && p->top_use" not in show_q or
        'strcmp(sc->kind, "DATABASES") == 0' not in show_q):
    bad.append("parse_show_query()'s USE exception is not exactly one USE "
               "first, with SHOW DATABASES refused")
for tag in sorted(built - named):
    bad.append(f"the admin branches build {tag}, which admin_clause_name() "
               f"does not name -- it would combine with other clauses")
for tag in sorted(named - built):
    bad.append(f"admin_clause_name() names {tag}, which no admin branch of "
               f"parse_clause_inner() builds -- stale, or built where this "
               f"check does not look")

if bad:
    print(f"check-admin-clauses: an administration command could combine "
          f"with other clauses ({PARSER}):")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-admin-clauses: OK -- the {len(named)} administration commands "
      f"the parser builds are each refused unless they are the whole statement "
      f"or follow a lone USE")
PY
