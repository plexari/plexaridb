#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-bolt-sql-binding.sh -- the Bolt server sends PostgreSQL no statement
# a client's value is written into.
#
# THE CLASS
#
# The Bolt server runs every client's Cypher, parameters and credentials
# through PostgreSQL as the pool login, before the switch to the client's
# role.  A value written into a statement's text -- a role name quoted by
# hand, a timeout formatted in, a parameter spliced -- is one quoting slip
# from running the client's SQL as that login.  Bound parameters ($1 ...)
# cannot be.
#
# WHAT IT CHECKS
#
# In bolt/src/*.rs:
#
# 1. The statement a tokio-postgres call takes (query, query_typed,
#    execute, batch_execute, simple_query, prepare ... -- the first
#    argument) is a string literal, a constant from bolt/src/sql.rs
#    (sql::NAME, crate::sql::NAME), or a field of the Statements built
#    there (....sql.name).  `if ... { A } else { B }` holds when A and B
#    do.  A function whose parameter is named `statement` passes it on: each
#    of its calls is held to the same forms at that position.
# 2. format! appears in bolt/src/sql.rs only in Statements::for_schema, and
#    formats in nothing but {schema} (the catalog's quoted schema name).
# 3. The role is set in one statement, sql::SET_ROLE, which binds it, and
#    reset in sql::RESET_ROLE: no other string in bolt/src calls
#    set_config('role' or is a SET ROLE or RESET ROLE statement.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, subprocess, sys

files = [f for f in subprocess.run(["git", "ls-files", "bolt/src"], capture_output=True,
                                   text=True).stdout.split() if f.endswith(".rs")]
CALLS = ("query", "query_typed", "query_one", "query_opt", "query_raw", "query_typed_raw",
         "execute", "execute_raw", "batch_execute", "simple_query", "prepare", "prepare_typed",
         "copy_in", "copy_out")
problems = []


def strip(src):
    """The source with comments blanked (strings kept, offsets kept)."""
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
            i = j
        elif c == '"' or (c == "r" and re.compile(r'r#*"').match(src, i)):
            m = re.compile(r'r(#*)"').match(src, i)
            if m:
                end = '"' + m.group(1)
                j = src.find(end, i + len(m.group(0)))
                j = n if j < 0 else j + len(end)
            else:
                j = i + 1
                while j < n and src[j] != '"':
                    j += 2 if src[j] == "\\" else 1
                j += 1
            out.append(src[i:j])
            i = j
        elif c == "'" and re.match(r"'(\\.|[^\\'])'", src[i:]):
            m = re.match(r"'(\\.|[^\\'])'", src[i:])
            out.append(m.group(0))
            i += len(m.group(0))
        else:
            out.append(c)
            i += 1
    return "".join(out)


def args_at(src, open_paren):
    """The top-level arguments of the call whose '(' is at open_paren."""
    depth, i, start, args = 0, open_paren, open_paren + 1, []
    while i < len(src):
        c = src[i]
        if c == '"':
            j = i + 1
            while j < len(src) and src[j] != '"':
                j += 2 if src[j] == "\\" else 1
            i = j + 1
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                args.append(src[start:i].strip())
                return [a for a in args if a]
        elif c == "," and depth == 1:
            args.append(src[start:i].strip())
            start = i + 1
        i += 1
    return args


CONST = re.compile(r"^(crate::)?sql::[A-Z][A-Z0-9_]*$")
FIELD = re.compile(r"^&?[\w.]*\bsql\.[a-z_][a-z0-9_]*(\.clone\(\))?$")
LITERAL = re.compile(r'^r?#*"')
IFELSE = re.compile(r"^if\b.*?\{\s*(.+?)\s*\}\s*else\s*\{\s*(.+?)\s*\}$", re.S)


def allowed(arg):
    a = arg.strip()
    m = IFELSE.match(a)
    if m:
        return allowed(m.group(1)) and allowed(m.group(2))
    return bool(LITERAL.match(a) or CONST.match(a) or FIELD.match(a))


def line_of(src, pos):
    return src.count("\n", 0, pos) + 1


sources = {f: strip(open(f, encoding="utf-8").read()) for f in files}

# Functions that take a statement: name -> position of the parameter.
wrappers = {}
for f, src in sources.items():
    for m in re.finditer(r"\bfn\s+(\w+)\s*(<[^>]*>)?\s*\(", src):
        params = args_at(src, m.end() - 1)
        names = [re.sub(r"^(mut\s+)?", "", p.split(":")[0]).strip() for p in params]
        if "statement" in names:
            pos = names.index("statement")
            if names and names[0] in ("self", "&self", "&mut self", "mut self"):
                pos -= 1            # a method call's arguments start after self
            wrappers[m.group(1)] = pos

for f, src in sources.items():
    for m in re.finditer(r"\.\s*(\w+)\s*\(", src):
        name = m.group(1)
        if name in CALLS:
            args = args_at(src, m.end() - 1)
            if not args:
                continue
            arg, what = args[0], f".{name}"
        elif name in wrappers:
            args = args_at(src, m.end() - 1)
            if len(args) <= wrappers[name]:
                continue
            arg, what = args[wrappers[name]], f".{name}"
        else:
            continue
        if arg in ("statement", "&statement"):
            continue                # the wrapper's own pass-through, checked at its calls
        if not allowed(arg):
            problems.append(f"{f}:{line_of(src, m.start())}: {what} passes a statement that is not "
                            f"a literal, a sql:: constant or a Statements field: {arg[:80]}")
    # free-function calls of wrappers: is_true(c, X), plan_cache_timer(..)
    for name, pos in wrappers.items():
        for m in re.finditer(r"(?<![.\w])" + re.escape(name) + r"\s*\(", src):
            before = src[max(0, m.start() - 3):m.start()]
            if re.search(r"fn\s*$", src[max(0, m.start() - 8):m.start()]):
                continue            # the definition
            args = args_at(src, m.end() - 1)
            if len(args) <= pos:
                continue
            arg = args[pos]
            if arg not in ("statement", "&statement") and not allowed(arg):
                problems.append(f"{f}:{line_of(src, m.start())}: {name} passes a statement that is "
                                f"not a literal, a sql:: constant or a Statements field: {arg[:80]}")

    # 2. format! only in Statements::for_schema, with {schema} alone
    body = None
    if f.endswith("bolt/src/sql.rs"):
        fm = re.search(r"\bfn\s+for_schema\s*\(", src)
        if fm:
            open_brace = src.find("{", fm.end())
            depth, j = 0, open_brace
            while j < len(src):
                depth += {"{": 1, "}": -1}.get(src[j], 0)
                if depth == 0:
                    break
                j += 1
            body = (open_brace, j)
    for m in re.finditer(r"\bformat!\s*\(", src):
        args = args_at(src, m.end() - 1)
        text = args[0] if args else ""
        holes = [h for h in re.findall(r"\{([^{}]*)\}", text.replace("{{", "").replace("}}", ""))]
        # Outside sql.rs a formatted string is a message: item 1 refuses
        # it as a statement wherever it is passed as one.
        if f.endswith("bolt/src/sql.rs"):
            if body is None or not (body[0] < m.start() < body[1]):
                problems.append(f"{f}:{line_of(src, m.start())}: format! outside "
                                f"Statements::for_schema")
            elif any(h != "schema" for h in holes) or len(args) > 1:
                problems.append(f"{f}:{line_of(src, m.start())}: Statements::for_schema formats "
                                f"in something other than {{schema}}: {text[:80]}")

    # 3. the role, set by sql::SET_ROLE alone
    for m in re.finditer(r'"(?:[^"\\]|\\.)*"', src):
        lit = m.group(0)
        if re.search(r"set_config\(\s*'role'", lit, re.I) or re.match(r'"\s*(RE)?SET\s+ROLE\b', lit, re.I):
            in_sql = f.endswith("bolt/src/sql.rs") and re.search(
                r"pub const (RE)?SET_ROLE: &str =\s*$", src[:m.start()])
            if not in_sql:
                problems.append(f"{f}:{line_of(src, m.start())}: a statement that sets the role "
                                f"other than sql::SET_ROLE: {lit[:80]}")

if not files:
    problems.append("no bolt/src/*.rs files: the rule checks nothing")
for p in problems:
    print("FAIL:", p)
if problems:
    sys.exit(1)
print(f"bolt SQL binding: {len(files)} files, every statement a constant, every value bound")
PY
