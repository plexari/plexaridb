#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-var-table-copies.sh — a variable table (CypherVarTable) is never
# copied by struct assignment: only through cypher_var_table_copy (a table
# of its own) or cypher_var_table_move (one owner at a time).
#
# THE CLASS
#
# A CypherVarTable holds a pointer to its entries buffer, and
# cypher_var_table_add frees that buffer when the table grows past its
# capacity.  A struct copy shares the buffer: when one copy grows, the
# other reads and writes freed memory; when it does not, a name one copy
# adds lands in the slot the other reads.  A UNION's imports copied that
# way into every arm, for example, make a subquery body such as
# COLLECT { UNWIND [10] AS x UNWIND [20] AS y RETURN x + y AS v
#           UNION RETURN a + ... + g AS v }
# under seven outer names crash the backend, and
# COLLECT { UNWIND [a + 10] AS x RETURN x AS v UNION UNWIND [a + 20] AS y
#           RETURN y AS v } answer [null, 21].
#
# WHAT IT FLAGS (in the tracked sources under src/query/cypher/)
#
#   1. An assignment or initializer whose target is a CypherVarTable value
#      (a variable, a struct field, or *p for a CypherVarTable *p), outside
#      cypher_var_table_copy and cypher_var_table_move themselves.
#   2. A memcpy sized by sizeof(CypherVarTable).
#   3. A function returning a CypherVarTable by value.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

HELPERS = {"cypher_var_table_copy", "cypher_var_table_move"}
files = [f for f in subprocess.run(["git", "ls-files", "src/query/cypher/*.c",
                                    "src/query/cypher/*.h"],
                                   capture_output=True, text=True,
                                   check=True).stdout.split()]

def blank(m):
    return re.sub(r"[^\n]", " ", m.group(0))

def strip(src):
    src = re.sub(r"/\*.*?\*/", blank, src, flags=re.S)
    src = re.sub(r"//[^\n]*", blank, src)
    src = re.sub(r'"(?:\\.|[^"\\\n])*"', blank, src)
    return re.sub(r"'(?:\\.|[^'\\\n])'", blank, src)

texts = {}
for f in files:
    try:
        texts[f] = strip(open(f, encoding="utf-8").read())
    except OSError:
        pass

DECL = re.compile(r"\b(?:const\s+)?(?:struct\s+)?([A-Z]\w+|int|bool|char|void)\s*(\*?)\s*(\w+)\s*(?=[;,=)\[])")

# struct name -> {field: (type, is_pointer)}
structs = {}
for f, t in texts.items():
    for m in re.finditer(r"typedef\s+struct\s+(\w+)?\s*\{(.*?)\}\s*(\w+)\s*;", t, re.S):
        fields = {}
        for d in DECL.finditer(m.group(2)):
            fields[d.group(3)] = (d.group(1), d.group(2) == "*")
        for name in (m.group(1), m.group(3)):
            if name:
                structs.setdefault(name, {}).update(fields)

FUNC = re.compile(r"^(\w+)\s*\(([^;{]*?)\)\s*\{", re.M)

def functions(t):
    """(return type text, name, params, body open, body close) per
    function defined with its name at column 0."""
    for m in FUNC.finditer(t):
        o = m.end() - 1
        depth, k = 0, o
        while k < len(t):
            depth += t[k] == "{"
            depth -= t[k] == "}"
            if depth == 0:
                break
            k += 1
        prev = t.rfind("\n", 0, m.start() - 1)
        yield t[prev + 1:m.start()].strip(), m.group(1), m.group(2), o, k

def globals_of(t):
    out = {}
    depth = 0
    for i, line in enumerate(t.split("\n")):
        if depth == 0:
            for d in DECL.finditer(line):
                out[d.group(3)] = (d.group(1), d.group(2) == "*")
        depth += line.count("{") - line.count("}")
    return out

def resolve(expr, scope):
    """(type, is_pointer) of a simple lvalue/rvalue chain, or None."""
    expr = expr.strip()
    deref = False
    if expr.startswith("*"):
        deref, expr = True, expr[1:].strip()
    m = re.fullmatch(r"(\w+)((?:\s*(?:\.|->)\s*\w+)*)", expr)
    if m is None:
        return None
    ty = scope.get(m.group(1))
    if ty is None:
        return None
    for op, field in re.findall(r"(\.|->)\s*(\w+)", m.group(2)):
        base, ptr = ty
        if (op == "->") != ptr or base not in structs or field not in structs[base]:
            return None
        ty = structs[base][field]
    if deref:
        if not ty[1]:
            return None
        ty = (ty[0], False)
    return ty

def strip_control(stmt):
    """The statement past a brace-less if / else / while / for head."""
    while True:
        m = re.match(r"else\b\s*", stmt)
        if m:
            stmt = stmt[m.end():]
            continue
        m = re.match(r"(?:if|while|for)\s*\(", stmt)
        if not m:
            return stmt
        depth, i = 0, m.end() - 1
        while i < len(stmt):
            depth += stmt[i] == "("
            depth -= stmt[i] == ")"
            if depth == 0:
                break
            i += 1
        stmt = stmt[i + 1:].strip()

def line(t, p):
    return t.count("\n", 0, p) + 1

bad = []
for f, t in texts.items():
    glob = globals_of(t)
    for rtype, name, params, o, k in functions(t):
        if re.search(r"\bCypherVarTable\s*$", rtype):
            bad.append(f"{f}:{line(t, o)}: {name} returns a CypherVarTable "
                       f"by value (a struct copy sharing its entries buffer)")
        if name in HELPERS:
            continue
        body = t[o:k]
        scope = dict(glob)
        for d in DECL.finditer(params + ";" + body):
            scope[d.group(3)] = (d.group(1), d.group(2) == "*")
        for am in re.finditer(r"(?<![=!<>+\-*/%&|^])=(?!=)", body):
            s = body.rfind(";", 0, am.start())
            s = max(s, body.rfind("{", 0, am.start()), body.rfind("}", 0, am.start()))
            stmt = strip_control(body[s + 1:am.start()].strip())
            dm = re.match(r"(?:static\s+)?(?:const\s+)?(?:struct\s+)?([A-Z]\w*|int|bool|char|void)\s+(?=[\w*])", stmt)
            if dm is not None:
                # a declaration: the declarator after the last top-level
                # comma, its own stars deciding pointer or value
                depth, cut = 0, dm.end()
                for ci in range(dm.end(), len(stmt)):
                    depth += stmt[ci] in "([{"
                    depth -= stmt[ci] in ")]}"
                    if stmt[ci] == "," and depth == 0:
                        cut = ci + 1
                decl = stmt[cut:].strip()
                lhs = decl
                ty = None if decl.startswith("*") else (dm.group(1), False)
                rhs_start = body[am.end():am.end() + 40].lstrip()
                if rhs_start.startswith("{"):
                    ty = None   # an initializer list, not a copy
            else:
                lhs = stmt
                ty = resolve(lhs, scope)
            if ty == ("CypherVarTable", False):
                bad.append(f"{f}:{line(t, o + am.start())}: {lhs} = ... copies a "
                           f"CypherVarTable by struct assignment; use "
                           f"cypher_var_table_copy or cypher_var_table_move")
        for mm in re.finditer(r"memcpy\s*\([^;]*sizeof\s*\(\s*CypherVarTable\s*\)", body):
            bad.append(f"{f}:{line(t, o + mm.start())}: memcpy of a whole "
                       f"CypherVarTable shares its entries buffer")

if bad:
    print("check-var-table-copies: a variable table is copied by struct "
          "assignment, sharing a buffer either copy may free:")
    for b in sorted(set(bad)):
        print("  " + b)
    sys.exit(1)
print("check-var-table-copies: OK")
PY
