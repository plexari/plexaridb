#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-executor-sql-literals.sh -- text from a Cypher statement reaches
# SQL as a quoted literal, never pasted into one.
#
# THE CLASS
#
# The executor composes SQL as text and runs it through SPI.  A name, a
# property key, a path, a string value or a temporal string the statement
# supplied must be quoted for SQL (quote_literal_cstr / quote_identifier),
# not dropped into a single-quoted literal.  Doubling the quote by hand is
# not enough either: it ignores the backslash, which a session can make
# significant.  check-sql-text-runners.sh holds the extension's SQL
# functions that build dynamic SQL from their arguments; this check holds
# the executor's C code that pastes statement text into SQL literals.
#
# WHAT IT FLAGS (src/query/cypher/)
#
#   1. A parsed name or path interpolated into a known SQL literal:
#      `pdb_create_graph('%s'`, `pdb_drop_graph('%s'`, `graph_name = '%s'`,
#      `properties#>'%s'`, a jsonb_set path `'%s'`.
#   2. A value cast inside SQL from a pasted literal: `'%s'::` or
#      `'%.*s'::`, and `to_date('%s'`.
#   3. jsonb_path_literal (cypher_exec_helpers.c), which builds every key
#      path's array literal, not quoting it with quote_literal_cstr: the
#      element writer handles array syntax only, not the SQL literal
#      around it.
#   4. Hand-doubled quotes: a character compared with '\'' and "''"
#      appended in its place.  Use quote_literal_cstr.
#   5. The database executors quote their name with quote_literal_cstr,
#      and the nested-path SET (nested_set_expr) takes its full path and
#      every prefix from jsonb_path_literal.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

files = subprocess.run(["git", "ls-files", "src/query/cypher/*.c"],
                       capture_output=True, text=True, check=True).stdout.split()

def blank(m):
    return re.sub(r"[^\n]", " ", m.group(0))

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", blank, src, flags=re.S)
    return re.sub(r"//[^\n]*", blank, src)

def line(t, p):
    return t.count("\n", 0, p) + 1

FUNC = re.compile(r"^(\w+)\s*\([^;{]*?\)\s*\{", re.M)

def functions(t):
    """(name, start, end) of each function defined with its name at
    column 0."""
    out = []
    for m in FUNC.finditer(t):
        o = m.end() - 1
        depth, k = 0, o
        while k < len(t):
            depth += t[k] == "{"
            depth -= t[k] == "}"
            if depth == 0:
                break
            k += 1
        out.append((m.group(1), o, k))
    return out

DANGER = [
    (re.compile(r"pdb_create_graph\(\s*'%s'"), "pdb_create_graph('%s')"),
    (re.compile(r"pdb_drop_graph\(\s*'%s'"), "pdb_drop_graph('%s')"),
    (re.compile(r"graph_name\s*(?:=|LIKE)\s*'%s'"), "graph_name = '%s'"),
    (re.compile(r"properties\s*#>>?\s*'%s'"), "properties#>'%s'"),
    (re.compile(r"jsonb_set\([^)]*'%s'"), "jsonb_set(... '%s')"),
]
CAST = re.compile(r"'%(?:\.\*)?s'::|to_date\(\s*'%s'")
DOUBLING = re.compile(r"==\s*'\\''[^\n]*\n[^\n]*\"''\"")

bad = []
texts = {}
for f in files:
    try:
        raw = open(f, encoding="utf-8").read()
    except OSError:
        continue
    t = strip_comments(raw)
    texts[f] = t
    for rx, why in DANGER:
        for m in rx.finditer(t):
            bad.append(f"{f}:{line(t, m.start())}: a parsed value is pasted into "
                       f"the SQL literal {why}; quote it and interpolate a bare %s")
    for m in CAST.finditer(t):
        bad.append(f"{f}:{line(t, m.start())}: a value is cast inside SQL from a "
                   f"pasted literal ({m.group(0)}); quote it with quote_literal_cstr")
    for m in DOUBLING.finditer(t):
        bad.append(f"{f}:{line(t, m.start())}: quotes doubled by hand; use "
                   f"quote_literal_cstr (it also handles the backslash)")

EXEC = "src/query/cypher/cypher_exec.c"
MUT = "src/query/cypher/cypher_exec_mutate.c"

def body_of(t, name):
    for n, o, k in functions(t):
        if n == name:
            return t[o:k + 1]
    return None

ex = texts.get(EXEC, "")
for fn, arg in (("exec_create_database", "cd->db_name"),
                ("exec_drop_database", "dd->db_name")):
    b = body_of(ex, fn)
    if b is None:
        bad.append(f"{EXEC}: {fn} not found; this rule guards its name quoting")
    elif re.search(r"quote_literal_cstr\(\s*" + re.escape(arg) + r"\s*\)", b) is None:
        bad.append(f"{EXEC}: {fn} does not quote {arg} with quote_literal_cstr")

HELP = "src/query/cypher/cypher_exec_helpers.c"
b = body_of(texts.get(HELP, ""), "jsonb_path_literal")
if b is None:
    bad.append(f"{HELP}: jsonb_path_literal not found; this rule guards its quoting")
elif re.search(r"quote_literal_cstr\(\s*path\.data\s*\)", b) is None:
    bad.append(f"{HELP}: jsonb_path_literal does not quote the array literal it "
               f"builds with quote_literal_cstr")

mut = texts.get(MUT, "")
nb = body_of(mut, "nested_set_expr")
if nb is None:
    bad.append(f"{MUT}: nested_set_expr not found; this rule guards the nested-path SET")
else:
    for call, what in (("jsonb_path_literal(parts, depth)", "full path"),
                       ("jsonb_path_literal(parts, i)", "prefixes")):
        if call not in nb:
            bad.append(f"{MUT}: the nested-path SET builder does not take its {what} "
                       f"from jsonb_path_literal")

if bad:
    print("check-executor-sql-literals: statement text may reach SQL unquoted:")
    for b in sorted(set(bad)):
        print("  " + b)
    sys.exit(1)
print("check-executor-sql-literals: OK")
PY
