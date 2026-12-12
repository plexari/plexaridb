#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-protocol-no-ddl.sh -- the Bolt and HTTP server define no database
# objects.
#
# THE CLASS
#
# The server is a client of the database.  What it creates there no review
# of the extension sees, no upgrade owns and no removal of the server
# drops.  A server that creates triggers on the graph tables, for example,
# makes every graph write in that database build JSON of its rows and call
# pg_notify whether or not anything subscribes, readable by any role that
# can LISTEN.
#
# WHAT IT CHECKS
#
# Every tracked source of the Bolt server (bolt/src/*.rs) is read as its
# string literals: each Rust literal alone and each concat! call's literals
# joined.  A literal that creates, replaces, alters or drops a
# function, procedure, trigger, table, index, view, sequence, type, schema,
# policy or role fails.  Objects the server needs belong in the extension's
# SQL, where the inventory and the reviews see them.
#
# CREATE EXTENSION is not one of them: the pool of a server running without
# authentication installs the extension itself if it is missing
# (sql::CREATE_EXTENSION), which adds no object of the server's own.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import re, subprocess, sys

DDL = re.compile(
    r"\b(?:CREATE(?:\s+OR\s+REPLACE)?|ALTER|DROP)\s+(?:TEMP(?:ORARY)?\s+|UNLOGGED\s+|CONSTRAINT\s+)?"
    r"(?:FUNCTION|PROCEDURE|TRIGGER|TABLE|INDEX|VIEW|MATERIALIZED\s+VIEW|SEQUENCE|TYPE|SCHEMA|POLICY|ROLE)\b",
    re.I)
LIT = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
files = [f for f in subprocess.check_output(
    ["git", "ls-files", "bolt/src"], text=True).split() if f.endswith(".rs")]
RLIT = re.compile(r'"((?:[^"\\]|\\.)*)"', re.S)


def rust_strings(text):
    """A Rust file's literals, each alone and each concat! call's joined,
    with line continuations (a backslash ending a line) taken out."""
    def unwrap(s):
        return re.sub(r"\\\n\s*", "", s)
    out = [(m.start(), unwrap(m.group(1))) for m in RLIT.finditer(text)]
    for c in re.finditer(r"\bconcat!\s*\(", text):
        depth, j = 1, c.end()
        while j < len(text) and depth:
            if text[j] == '"':
                m = RLIT.match(text, j)
                j = m.end() if m else j + 1
                continue
            depth += {"(": 1, ")": -1}.get(text[j], 0)
            j += 1
        out.append((c.start(), "".join(unwrap(m.group(1)) for m in RLIT.finditer(text, c.end(), j))))
    return out

def strip_comments(text):
    # Comments out, string literals kept; line breaks kept for line numbers.
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("/*", i):
            j = text.find("*/", i + 2); j = n if j < 0 else j + 2
            out.append("\n" * text.count("\n", i, j)); i = j
        elif text.startswith("//", i):
            j = text.find("\n", i); j = n if j < 0 else j
            i = j
        elif text[i] == '"':
            m = LIT.match(text, i)
            if not m:
                out.append(text[i]); i += 1; continue
            out.append(m.group(0)); i = m.end()
        elif text[i] == "'":
            j = i + 1
            while j < n and text[j] != "'":
                j += 2 if text[j] == "\\" else 1
            out.append(text[i:j + 1]); i = j + 1
        else:
            out.append(text[i]); i += 1
    return "".join(out)

bad = []
if not files:
    bad.append("no server source found (bolt/src): this check reads nothing")
for f in files:
    try:
        text = strip_comments(open(f, encoding="utf-8", errors="replace").read())
    except (IsADirectoryError, FileNotFoundError):
        continue
    for pos, joined in rust_strings(text):
        for m in DDL.finditer(joined):
            line = text.count("\n", 0, pos) + 1
            bad.append(f"{f}:{line}: {joined[max(0, m.start() - 20):m.end() + 40].strip()}")
            break
if bad:
    print("check-protocol-no-ddl: the server defines database objects:")
    for b in bad:
        print("  " + b)
    print("Move the object into the extension's SQL (sql/), where it is reviewed and inventoried.")
    sys.exit(1)
print(f"check-protocol-no-ddl: ok ({len(files)} files)")
PY
