#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-c-null-args.sh -- no SQL-callable C function crashes on a NULL
# argument or on empty input.
#
# THE CLASS
#
# A LANGUAGE C function that is not STRICT is called with NULL wherever its
# caller writes one.  An entry that reads a text, array or jsonb argument
# with PG_GETARG_* before testing PG_ARGISNULL dereferences a NULL datum:
# a call such as pdb_cypher(NULL) takes the backend down, and with it every
# session of the cluster, for any role allowed to call it (the ACL helpers
# have their own check, check-acl-helpers.sh).  A set-returning entry in
# materialize mode that returns before building its result set -- no
# nodes, an empty array, a NULL argument meaning "all" -- does the same: a
# bare PG_RETURN_VOID() there is read as one row of the result type built
# from a null pointer.
#
# THE RULE
#
#   1. Every LANGUAGE C declaration under sql/ (the extension's numbered
#      files and the modules) names a C entry that exists, and is STRICT
#      everywhere it is declared, or its entry -- and every function the
#      entry passes fcinfo to -- reads argument n only after it tests it:
#      PG_ARGISNULL(n), fcinfo->args[n].isnull, or PDB_REQUIRE_ARGS(..., n,
#      "name", ...) (src/include/pdb_args.h), which raises "name must not
#      be null".  The test precedes the read in the text.
#   2. A set-returning C entry in materialize mode returns before it sets
#      its result set (setResult, InitMaterializedSRF) only through
#      PDB_SRF_RETURN_EMPTY() (src/include/plexaridb.h), never a bare
#      PG_RETURN_VOID(), PG_RETURN_NULL() or return (Datum) 0.
#   3. The two helpers keep their substance: pdb_require_args tests
#      PG_ARGISNULL and raises; PDB_SRF_RETURN_EMPTY sets materialize mode
#      and leaves no tuplestore.
# test/tap/t/025_c_null_args.pl calls every non-STRICT C function of the
# extension with NULL in each position, and every set-returning one on
# the empty graph, in a cluster of its own.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys

bad = []


def strip_c(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    return re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), s)


def sql_statements(text):
    """(offset, text) of each CREATE FUNCTION statement, quotes respected."""
    out = []
    n = len(text)
    for st in (m.start() for m in re.finditer(r"(?i)\bCREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\b", text)):
        j = st
        while j < n:
            c = text[j]
            if c == "'":
                j += 1
                while j < n and not (text[j] == "'" and not text.startswith("''", j)):
                    j += 2 if text.startswith("''", j) else 1
            elif c == "$":
                m = re.compile(r"\$[A-Za-z_]*\$").match(text, j)
                if m:
                    k = text.find(m.group(0), j + len(m.group(0)))
                    j = k + len(m.group(0)) if k >= 0 else n
                    continue
            elif text.startswith("--", j):
                k = text.find("\n", j)
                j = k if k >= 0 else n
                continue
            elif c == ";":
                break
            j += 1
        out.append((st, text[st:j]))
    return out


def declarations():
    for path in sorted(glob.glob("sql/extension/[0-9]*.sql")
                       + glob.glob("sql/modules/**/*.sql", recursive=True)):
        text = open(path, encoding="utf-8").read()
        for off, stmt in sql_statements(text):
            m = re.match(r"(?is)CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([\w.\"]+)\s*\(", stmt)
            if not m:
                continue
            depth, k = 0, m.end() - 1
            while k < len(stmt):
                depth += {"(": 1, ")": -1}.get(stmt[k], 0)
                if depth == 0:
                    break
                k += 1
            args, cur, d = [], "", 0
            for ch in stmt[m.end():k]:
                d += {"(": 1, ")": -1}.get(ch, 0)
                if ch == "," and d == 0:
                    args.append(cur.strip()); cur = ""
                else:
                    cur += ch
            if cur.strip():
                args.append(cur.strip())
            nargs = sum(1 for a in args if not re.match(r"(?i)OUT\s", a))
            rest = re.sub(r"(\$[A-Za-z_]*\$).*?\1", " ", stmt[k + 1:], flags=re.S)
            if not re.search(r"(?i)\bLANGUAGE\s+'?c'?\b", rest):
                continue
            sym = re.search(r"(?is)\bAS\s+'[^']*'\s*,\s*'(\w+)'", rest)
            yield {"where": f"{path}:{text.count(chr(10), 0, off) + 1}",
                   "name": m.group(1).replace('"', "").split(".")[-1],
                   "sym": sym.group(1) if sym else m.group(1).replace('"', "").split(".")[-1],
                   "nargs": nargs,
                   "strict": bool(re.search(r"(?i)\bSTRICT\b|RETURNS\s+NULL\s+ON\s+NULL\s+INPUT", rest))}


funcs, entries = {}, {}
for path in glob.glob("src/**/*.c", recursive=True):
    t = strip_c(open(path, encoding="utf-8", errors="replace").read())
    for m in re.finditer(r"PG_FUNCTION_INFO_V1\(\s*(\w+)\s*\)", t):
        entries.setdefault(m.group(1), path)
    for m in re.finditer(r"^(\w+)\s*\([^;{]*?\)\s*\{", t, re.M):
        i, depth = m.end(), 1
        while i < len(t) and depth:
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        funcs.setdefault(m.group(1), (path, t[m.end():i]))

READ = re.compile(r"\bPG_GETARG_\w+\s*\(\s*(\w+)\s*\)|\bfcinfo->args\[\s*(\w+)\s*\]\.value")
TEST = re.compile(r"\bPG_ARGISNULL\s*\(\s*(\w+)\s*\)|\bfcinfo->args\[\s*(\w+)\s*\]\.isnull")


def unchecked(sym, seen):
    """Argument numbers read before a test, in sym and its fcinfo helpers."""
    if sym in seen or sym not in funcs:
        return set()
    seen.add(sym)
    body = funcs[sym][1]
    tested = {}
    for m in TEST.finditer(body):
        tested.setdefault(m.group(1) or m.group(2), m.start())
    for m in re.finditer(r"\bPDB_REQUIRE_ARGS\s*\(([^;]*)\)\s*;", body):
        for a in re.findall(r"(?:^|,)\s*(\w+)\s*,\s*\"", m.group(1)):
            tested.setdefault(a, m.start())
    out = set()
    for m in READ.finditer(body):
        a = m.group(1) or m.group(2)
        if a not in tested or tested[a] > m.start():
            out.add(a)
    for m in re.finditer(r"\b(\w+)\s*\(\s*fcinfo\b", body):
        if not m.group(1).startswith("PG_"):
            out |= unchecked(m.group(1), seen)
    return out


decls = list(declarations())
for d in decls:
    if d["sym"] not in entries:
        bad.append(f"{d['where']}: {d['name']} names C entry {d['sym']}, which "
                   f"no PG_FUNCTION_INFO_V1 defines")
        continue
    if d["strict"]:
        continue
    reads = unchecked(d["sym"], set())
    late = sorted(a for a in reads if not a.isdigit() or int(a) < d["nargs"])
    if late:
        bad.append(f"{d['where']}: {d['name']} is not STRICT and its entry "
                   f"{d['sym']} ({entries[d['sym']]}) reads argument(s) "
                   f"{', '.join(late)} before testing them (declare it STRICT, "
                   f"or PDB_REQUIRE_ARGS / PG_ARGISNULL first)")

# 2. a materialize-mode entry's early returns
srfs = 0
for sym, path in sorted(entries.items()):
    if sym not in funcs:
        continue
    body = funcs[sym][1]
    if not re.search(r"SFRM_Materialize|\bsetResult\b|InitMaterializedSRF", body):
        continue
    srfs += 1
    marks = [m.start() for m in re.finditer(r"\bsetResult\b|InitMaterializedSRF", body)]
    first = min(marks) if marks else len(body)
    for m in re.finditer(r"PG_RETURN_VOID\s*\(\s*\)|PG_RETURN_NULL\s*\(\s*\)|return\s+\(Datum\)\s*0\s*;",
                         body[:first]):
        bad.append(f"{path}: {sym} returns before it sets its result set with "
                   f"'{m.group(0)}' (PDB_SRF_RETURN_EMPTY())")

# 3. the helpers
args_h = strip_c(open("src/include/pdb_args.h", encoding="utf-8").read())
if not re.search(r"pdb_require_args\s*\(\s*FunctionCallInfo\s+fcinfo\s*,\s*\.\.\.\s*\)\s*\{"
                 r".*?PG_ARGISNULL\s*\(\s*n\s*\).*?ereport\s*\(\s*ERROR", args_h, re.S) or \
   not re.search(r"#define\s+PDB_REQUIRE_ARGS\s*\(\s*\.\.\.\s*\)[^\n]*\\\s*\n[^\n]*\\\s*\n\s*pdb_require_args\s*\(\s*fcinfo\s*,\s*__VA_ARGS__\s*,\s*-1\s*\)",
                 args_h):
    bad.append("src/include/pdb_args.h: pdb_require_args / PDB_REQUIRE_ARGS no "
               "longer test each listed argument and raise")
px = strip_c(open("src/include/plexaridb.h", encoding="utf-8").read())
mm = re.search(r"#define\s+PDB_SRF_RETURN_EMPTY\s*\(\s*\)(.*?)while\s*\(\s*0\s*\)", px, re.S)
if mm is None or not re.search(r"->returnMode\s*=\s*SFRM_Materialize", mm.group(1)) or \
   not re.search(r"->setResult\s*=\s*NULL", mm.group(1)) or \
   not re.search(r"return\s+\(Datum\)\s*0", mm.group(1)):
    bad.append("src/include/plexaridb.h: PDB_SRF_RETURN_EMPTY no longer returns "
               "an empty materialized result")

if bad:
    print("check-c-null-args: a SQL-callable C function could crash on a NULL "
          "argument or on empty input:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-c-null-args: OK ({len(decls)} LANGUAGE C declarations, "
      f"{sum(1 for d in decls if d['strict'])} STRICT, the rest testing each "
      f"argument before reading it; {srfs} materialize-mode entries return "
      f"early only through PDB_SRF_RETURN_EMPTY)")
PY
