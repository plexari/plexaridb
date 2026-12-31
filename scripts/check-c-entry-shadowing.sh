#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-c-entry-shadowing.sh -- a C entry point is what its SQL name runs.
#
# THE CLASS
#
# A C function exported with PG_FUNCTION_INFO_V1 runs only through a SQL
# declaration that names it (LANGUAGE C, AS 'MODULE_PATHNAME', 'symbol').
# When the SQL name is instead defined in plpgsql or SQL, the C function is
# dead: its checks never run, a fix made to it changes nothing, and the
# suite stays green.  A Cypher function registrar that parsed the body in C
# went unused this way while a plpgsql copy that only stored the row ran.
# A C entry point that no SQL declaration names at all is dead the same
# way: kept compiling, read by reviewers, reached by nothing.
#
# THE RULE
#
# For every PG_FUNCTION_INFO_V1 symbol in the tracked C under src/:
#
#  1. No function or procedure of the same name is defined in
#     sql/extension/ or sql/modules/ in a language other than C, unless a
#     LANGUAGE C declaration points at the symbol and the other definition
#     takes different argument types (an overload beside the C one, not a
#     copy that replaces it).  Argument types are compared by count and by
#     each argument's last word, with OUT arguments, names and defaults
#     left out.
#  2. Some LANGUAGE C declaration in sql/extension/, sql/modules/ or the
#     enterprise extension's SQL names the symbol (AS 'MODULE_PATHNAME',
#     'symbol', or a C function of the symbol's own name).  An entry point
#     nothing declares is code no query can reach.  BEFORE_UPDATE names
#     the exceptions: a function that a released version declares, and that a
#     database still calls between the installation of the new library and
#     ALTER EXTENSION plexaridb UPDATE.  An upgrade script has to drop it.
#
# There is no other baseline.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, re, subprocess, sys

def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True)

r = git("ls-files", "src")
c_files = [f for f in r.stdout.split() if f.endswith(".c")] if r.returncode == 0 else []
if not c_files:
    c_files = sorted(glob.glob("src/**/*.c", recursive=True))

def c_code(s):
    """C text with comments and string literals blanked."""
    return re.sub(r'/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\\n])*"',
                  lambda m: " " if not m.group(0).startswith('"') else '""', s, flags=re.S)

symbols = {}
for f in c_files:
    for m in re.finditer(r"\bPG_FUNCTION_INFO_V1\s*\(\s*(\w+)\s*\)", c_code(open(f, encoding="utf-8", errors="replace").read())):
        symbols.setdefault(m.group(1), f)

def statements(s):
    """(start offset, statement text with comments removed) for each
    top-level statement; dollar-quoted and single-quoted text is kept
    whole so a semicolon inside a body ends nothing."""
    out, buf, i, n, start = [], [], 0, len(s), 0
    while i < n:
        c = s[i]
        if s.startswith("--", i):
            j = s.find("\n", i)
            i = n if j < 0 else j
            continue
        if s.startswith("/*", i):
            j = s.find("*/", i + 2)
            i = n if j < 0 else j + 2
            buf.append(" ")
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if s[j] == "'" and j + 1 < n and s[j + 1] == "'":
                    j += 2
                    continue
                if s[j] == "'":
                    break
                j += 1
            buf.append(s[i:j + 1])
            i = j + 1
            continue
        if c == "$" and not (i > 0 and (s[i - 1].isalnum() or s[i - 1] == "_")):
            m = re.match(r"\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$", s[i:])
            if m:
                tag = m.group(0)
                j = s.find(tag, i + len(tag))
                j = n if j < 0 else j + len(tag)
                buf.append(" $BODY$ ")
                i = j
                continue
        if c == ";":
            out.append((start, "".join(buf)))
            buf, start = [], i + 1
            i += 1
            continue
        buf.append(c)
        i += 1
    if "".join(buf).strip():
        out.append((start, "".join(buf)))
    return out

DECL = re.compile(r"^\s*CREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+"
                  r"(?:\"?\w+\"?\s*\.\s*)?\"?(\w+)\"?\s*\(", re.I)
LANG = re.compile(r"\bLANGUAGE\s+'?\"?(\w+)", re.I)
C_AS = re.compile(r"\bAS\s+'[^']*'\s*,\s*'(\w+)'", re.I)

c_declared = set()          # symbols some LANGUAGE C declaration names
c_sigs = set()              # (name, argument types) of each C declaration
other = []                  # (name, argument types, site) of each other one

def arg_types(stmt, open_paren):
    """The argument list's types as a tuple, read from the text after the
    name's opening parenthesis: OUT arguments, names and defaults dropped,
    each argument reduced to its last word."""
    depth, j = 1, open_paren
    while j < len(stmt) and depth:
        depth += (stmt[j] == "(") - (stmt[j] == ")")
        j += 1
    inner = stmt[open_paren:j - 1]
    parts, depth, cur = [], 0, ""
    for ch in inner:
        if ch == "," and depth == 0:
            parts.append(cur)
            cur = ""
            continue
        depth += (ch == "(") - (ch == ")")
        cur += ch
    parts.append(cur)
    out = []
    for a in parts:
        a = re.split(r"(?i)\bdefault\b|=", a)[0]
        a = re.sub(r"\([^)]*\)", "", a).strip().lower()
        if not a or re.match(r"out\b", a):
            continue
        a = re.sub(r"^(?:in|inout|variadic)\s+", "", a)
        out.append(a.split()[-1])
    return tuple(out)
sql_files = sorted(glob.glob("sql/extension/[0-9]*.sql")) + \
            sorted(glob.glob("sql/modules/**/*.sql", recursive=True))
# The enterprise extension's SQL declares nothing in this library's name
# space but may name its symbols; read for rule 2 only.
ent_files = sorted(glob.glob("enterprise/sql/*.sql")) + \
            sorted(glob.glob("enterprise/*.sql"))
for path in sql_files + ent_files:
    text = open(path, encoding="utf-8", errors="replace").read()
    for start, stmt in statements(text):
        m = DECL.match(stmt)
        if not m:
            continue
        name = m.group(1).lower()
        sig = arg_types(stmt, m.end())
        lang = LANG.search(stmt)
        lang = lang.group(1).lower() if lang else ""
        if lang == "c":
            sym = C_AS.search(stmt)
            c_declared.add(sym.group(1) if sym else name)
            c_sigs.add((name, sig))
        elif path in sql_files:
            at = re.compile(r"\bCREATE\b", re.I).search(text, start)
            line = text.count("\n", 0, at.start() if at else start) + 1
            other.append((name, sig, f"{path}:{line} ({lang or 'no language'})"))

found = {}
for name, sig, site in other:
    sym = next((k for k in symbols if k.lower() == name), None)
    if sym is None or sym in found:
        continue
    if sym in c_declared and (name, sig) not in c_sigs:
        continue
    found[sym] = f"{symbols[sym]} exports {sym}; {site} defines the SQL name"

BEFORE_UPDATE = {
    "pdb_tenant_refuse_statement":
        "the trigger of pdb_nodes_staging, whose rows are moved before the update drops the table",
}
dropped = " ".join(open(f, encoding="utf-8").read()
                   for f in glob.glob("sql/extension/versions/plexaridb--*--*.sql"))
for sym in BEFORE_UPDATE:
    if sym in symbols and sym not in c_declared and \
            re.search(r"^DROP FUNCTION " + sym + r"\(", dropped, re.M):
        c_declared.add(sym)

unnamed = sorted(sym for sym in symbols if sym not in c_declared and sym not in found)

bad = ["  " + found[sym] + " (the C function never runs)" for sym in sorted(found)]
bad += [f"  {symbols[sym]} exports {sym}; no LANGUAGE C declaration names it" for sym in unnamed]
if bad:
    print("check-c-entry-shadowing: a C entry point no query reaches.")
    print("\n".join(bad))
    print("Fix: declare the SQL name LANGUAGE C (AS 'MODULE_PATHNAME', 'symbol') in place")
    print("of any other definition, or remove the dead C function.")
    sys.exit(1)
print(f"check-c-entry-shadowing: OK ({len(symbols)} C entry points, each declared LANGUAGE C or listed)")
PY
