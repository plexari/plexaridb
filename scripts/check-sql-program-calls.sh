#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-sql-program-calls.sh -- the extension never runs a server program
# or opens a database connection under any role but its caller's.
#
# THE CLASS
#
# COPY ... TO PROGRAM and COPY ... FROM PROGRAM run a shell command as the
# server's operating-system user.  PostgreSQL lets only a superuser or a
# member of pg_execute_server_program do so, and checks the role running
# the COPY.  Two ways around that check put a shell in the hands of any
# role granted a function:
#   - a dblink call (dblink_exec, dblink, dblink_connect, ...) opens a new
#     connection as whatever role its connection string names, or as the
#     server's own role when the string names none, and runs the COPY
#     there;
#   - a SECURITY DEFINER function runs the COPY as the function's owner.
#
# THE RULE (every .sql file under sql/ and enterprise/, the C sources under
# src/ and enterprise/ and the Rust sources under bolt/, comments left out)
#
# 1. No COPY ... TO PROGRAM anywhere: nothing the extension does writes
#    to a program.
# 2. No call to a dblink function: the extension opens no connection of
#    its own.
# 3. A function or procedure whose body runs COPY ... FROM PROGRAM is not
#    SECURITY DEFINER, neither where it is created nor by a later ALTER,
#    so PostgreSQL's privilege check judges the caller.
#
# The rule reads text: a keyword assembled from pieces ('TO ' ||
# 'PROGRAM') or a definer reached through another function's call is not
# seen.
#
# Pass a repository root to check another tree (scripts/check-rule-teeth.sh
# does, on a mutated copy).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import glob, os, re, sys

root = sys.argv[1]
bad = []


def strip_sql(t):
    """SQL text with -- and /* */ comments blanked; string literals kept,
    since a command reaches EXECUTE through them."""
    out, i, n = [], 0, len(t)
    while i < n:
        if t.startswith("--", i):
            j = t.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif t.startswith("/*", i):
            j = t.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", t[i:j]))
            i = j
        else:
            out.append(t[i])
            i += 1
    return "".join(out)


def strip_c(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def line_of(t, pos):
    return t.count("\n", 0, pos) + 1


TO_PROGRAM = re.compile(r"\bTO\s+PROGRAM\b", re.I)
FROM_PROGRAM = re.compile(r"\bFROM\s+PROGRAM\b", re.I)
DBLINK = re.compile(r"\bdblink(?:_[a-z_]+)?\s*\(", re.I)
FUNC = re.compile(r"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+([\w.\"]+)\s*\(", re.I)
ALTER = re.compile(r"\bALTER\s+(?:FUNCTION|PROCEDURE|ROUTINE)\s+([\w.\"]+)[^;]*?\bSECURITY\s+DEFINER\b", re.I | re.S)

sql_files = sorted(glob.glob(os.path.join(root, "sql", "**", "*.sql"), recursive=True) +
                   glob.glob(os.path.join(root, "enterprise", "**", "*.sql"), recursive=True))
c_files = sorted(glob.glob(os.path.join(root, "src", "**", "*.[ch]"), recursive=True) +
                 glob.glob(os.path.join(root, "enterprise", "**", "*.[ch]"), recursive=True) +
                 glob.glob(os.path.join(root, "bolt", "**", "*.rs"), recursive=True))
program_runners = set()
alters = []

for path in sql_files + c_files:
    rel = os.path.relpath(path, root)
    raw = open(path, encoding="utf-8", errors="replace").read()
    t = strip_sql(raw) if path.endswith(".sql") else strip_c(raw)
    for m in TO_PROGRAM.finditer(t):
        bad.append(f"  {rel}:{line_of(t, m.start())}: COPY ... TO PROGRAM")
    for m in DBLINK.finditer(t):
        bad.append(f"  {rel}:{line_of(t, m.start())}: a dblink call ({m.group(0).rstrip('( ')})")
    if not path.endswith(".sql"):
        continue
    # 3. Each function's text runs from its CREATE to the next one.
    starts = [m for m in FUNC.finditer(t)]
    for k, m in enumerate(starts):
        end = starts[k + 1].start() if k + 1 < len(starts) else len(t)
        body = t[m.start():end]
        if FROM_PROGRAM.search(body):
            program_runners.add(m.group(1).split(".")[-1].strip('"').lower())
            if re.search(r"\bSECURITY\s+DEFINER\b", body, re.I):
                bad.append(f"  {rel}:{line_of(t, m.start())}: {m.group(1)} runs COPY ... FROM PROGRAM "
                           "as SECURITY DEFINER")
    for m in ALTER.finditer(t):
        alters.append((rel, line_of(t, m.start()), m.group(1).split(".")[-1].strip('"').lower()))

for rel, n, name in alters:
    if name in program_runners:
        bad.append(f"  {rel}:{n}: {name} runs COPY ... FROM PROGRAM and is altered to SECURITY DEFINER")

if bad:
    print("check-sql-program-calls: the extension runs a program or opens a connection "
          "outside its caller's privileges:")
    print("\n".join(bad))
    print("  A server program runs only under COPY's own privilege check, as the caller:")
    print("  no TO PROGRAM, no dblink, no FROM PROGRAM in a SECURITY DEFINER function.")
    sys.exit(1)
print(f"check-sql-program-calls: OK ({len(sql_files)} SQL and {len(c_files)} C and Rust files; "
      "no TO PROGRAM, no dblink call, no FROM PROGRAM as definer)")
PY
