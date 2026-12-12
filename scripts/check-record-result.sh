#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-record-result.sh -- a C function whose row type is the caller's
# column definition list builds no row of a type it did not compute.
#
# THE CLASS
#
# A function declared RETURNS [SETOF] record without OUT parameters takes
# its row type from the column definition list the caller writes.  A
# function that asks get_call_result_type() for that descriptor and forms
# every row from, say, an int4 and a float8 under it, whatever the caller
# declared, lets `AS t(a text, b text)` read the integer as a pointer (a
# crash, or a read of the server's memory, open to any role), and lets a
# column of a type SQL cannot otherwise make a value of (pdb_scan_token,
# the mark the node-key rewrite uses) come back non-NULL.
#
# THE RULE
#
# Every C symbol behind a RETURNS [SETOF] record declaration without OUT or
# INOUT parameters, in sql/extension/ and sql/modules/, either calls
# pdb_require_record_result() (plexaridb.h), which refuses a list that is
# not its own row type, or builds its rows from a descriptor of its own
# (CreateTemplateTupleDesc) and never asks for the caller's
# (get_call_result_type, expectedDesc).  A new such function fails until it
# does one or the other.
#
# KNOWN LIMITS: a C symbol named through a variable or a macro is not
# followed; functions in other languages are PostgreSQL's to check (plpgsql's
# RETURN QUERY compares every column's type with the caller's list).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys

HEAD = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([\w.\"]+)\s*\(", re.I)


def balanced(t, i):
    depth, j = 1, i
    while j < len(t) and depth:
        depth += {"(": 1, ")": -1}.get(t[j], 0)
        j += 1
    return j


def statement_end(t, i):
    n, j = len(t), i
    while j < n:
        if t.startswith("--", j):
            k = t.find("\n", j)
            j = n if k < 0 else k
            continue
        if t[j] == "'":
            k = j + 1
            while k < n:
                if t[k] == "'" and t[k + 1:k + 2] == "'":
                    k += 2
                    continue
                if t[k] == "'":
                    break
                k += 1
            j = k + 1
            continue
        m = re.match(r"\$(\w*)\$", t[j:])
        if m:
            k = t.find(m.group(0), j + len(m.group(0)))
            j = n if k < 0 else k + len(m.group(0))
            continue
        if t[j] == ";":
            return j
        j += 1
    return n


symbols = {}        # C symbol -> [where it is declared]
files = sorted(glob.glob("sql/extension/0*.sql")) + \
    sorted(glob.glob("sql/modules/**/*.sql", recursive=True))
for f in files:
    t = open(f).read()
    for m in HEAD.finditer(t):
        aend = balanced(t, m.end())
        args = t[m.end():aend - 1]
        rest = t[aend:statement_end(t, aend)]
        if not re.match(r"\s*RETURNS\s+(SETOF\s+)?record\b", rest, re.I):
            continue
        if re.search(r"\b(OUT|INOUT)\b", args, re.I):
            continue
        if not re.search(r"LANGUAGE\s+C\b", rest, re.I):
            continue
        c = re.search(r"'(?:MODULE_PATHNAME|\$libdir/\w+)'\s*,\s*'(\w+)'", rest, re.I)
        if c is None:
            print(f"check-record-result: {f}: {m.group(1)} returns record in C with no "
                  "C symbol this check can read")
            sys.exit(1)
        symbols.setdefault(c.group(1), []).append(f"{f}: {m.group(1)}")

sources = {p: open(p).read() for p in sorted(glob.glob("src/**/*.c", recursive=True))}
bad = []
for sym, where in sorted(symbols.items()):
    body = None
    for path, text in sources.items():
        m = re.search(r"^" + re.escape(sym) + r"\s*\(\s*PG_FUNCTION_ARGS\s*\)\s*\{", text, re.M)
        if m is None:
            continue
        i, depth = m.end(), 1
        while depth and i < len(text):
            depth += {"{": 1, "}": -1}.get(text[i], 0)
            i += 1
        body = text[m.end():i]
        break
    if body is None:
        bad.append(f"{sym} ({'; '.join(where)}): no C definition found")
        continue
    if "pdb_require_record_result(" in body:
        continue
    if "CreateTemplateTupleDesc(" in body and "get_call_result_type(" not in body and \
            "expectedDesc" not in body:
        continue
    bad.append(f"{sym} ({'; '.join(where)}): forms rows under the caller's column list "
               "without pdb_require_record_result()")

if bad:
    print("check-record-result: a function builds rows of a type the caller chose:")
    print("\n".join("  " + b for b in bad))
    print("Call pdb_require_record_result() on the caller's descriptor before computing,")
    print("or build the rows from a descriptor of the function's own.")
    sys.exit(1)
print(f"check-record-result: {len(symbols)} C function(s) return a caller-typed record; "
      "each refuses a list that is not its own row type")
PY
