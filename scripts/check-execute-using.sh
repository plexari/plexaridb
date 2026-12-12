#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-execute-using.sh -- a dynamic statement with parameters is given
# their values.
#
# THE CLASS
#
# PL/pgSQL's EXECUTE runs a statement built as text.  A statement that
# names parameters ($1, $2, ...) needs their values in a USING clause;
# without one it fails on every call with "there is no parameter $1".
# format() arguments after the string fill %I, %L and %s, never $n, so
# passing the values there does not help.  Inside an exception block that
# catches the error the function goes on with a stand-in value: the TTL
# status reported -1 expired rows for every policy, on every call.
#
# THE RULE
#
# In sql/**/*.sql (the frozen version scripts aside), an EXECUTE statement
# (up to its semicolon) whose text holds $1, $2, ... also holds USING.
# EXECUTE PROCEDURE and EXECUTE FUNCTION in a trigger definition are not
# dynamic statements and pass.

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 -I - "$ROOT" <<'EOF'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
files = [p for p in root.joinpath("sql").rglob("*.sql")
         if "versions" not in p.relative_to(root).parts]

execute = re.compile(r"\bEXECUTE\b")
trigger_call = re.compile(r"EXECUTE\s+(PROCEDURE|FUNCTION)\b", re.I)
param = re.compile(r"\$\d")
using = re.compile(r"\bUSING\b", re.I)

findings = []
for path in sorted(files):
    text = path.read_text(errors="replace")
    for m in execute.finditer(text):
        end = text.find(";", m.end())
        stmt = text[m.start():end if end >= 0 else len(text)]
        if trigger_call.match(stmt):
            continue
        if param.search(stmt) and not using.search(stmt):
            line = text.count("\n", 0, m.start()) + 1
            findings.append(f"{path.relative_to(root)}:{line}: EXECUTE names "
                            "a parameter ($n) but passes no USING values")

if findings:
    for f in findings:
        print(f)
    print(f"check-execute-using: FAIL -- {len(findings)} statement(s) that fail "
          "on every call; give the values in USING")
    sys.exit(1)
print("check-execute-using: OK")
EOF
