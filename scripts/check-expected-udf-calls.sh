#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-expected-udf-calls.sh -- a registered Cypher function is callable.
#
# THE CLASS
#
# An expected file is the assertion of a regression test, so a wrong
# answer recorded there passes forever.  A test registered user Cypher
# functions, every registration succeeded, and every call to them was
# recorded as failing with UnknownFunction: the function could be stored
# but never called, and the suite held that as correct.
#
# THE RULE
#
# In an expected file under test/, a successful
# pdb_register_cypher_function('name', ...) -- one whose output shows a
# row count before any ERROR line -- is not followed, before a drop of the
# same name, by an UnknownFunction error naming that function.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${1:-$ROOT}"

python3 -I - <<'PY'
import glob, re, sys

REG = re.compile(r"pdb_register_cypher_function\(\s*'((?:[^']|'')*)'")
DROP = re.compile(r"pdb_drop_cypher_function\(\s*'((?:[^']|'')*)'")
UNKNOWN = re.compile(r"UnknownFunction\W+function '((?:[^']|'')*)'")
ROWS = re.compile(r"^\(\d+ rows?\)\s*$")

files = sorted(set(glob.glob("test/expected/*.out")) |
               set(glob.glob("test/**/expected/*.out", recursive=True)))
bad = []
for path in files:
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    live = {}
    for i, line in enumerate(lines):
        m = REG.search(line)
        if m and not line.lstrip().startswith("--"):
            ok = None
            for nxt in lines[i + 1:]:
                if nxt.startswith("ERROR:"):
                    ok = False
                    break
                if ROWS.match(nxt):
                    ok = True
                    break
            if ok:
                live[m.group(1).replace("''", "'")] = i + 1
            continue
        m = DROP.search(line)
        if m and not line.lstrip().startswith("--"):
            live.pop(m.group(1).replace("''", "'"), None)
            continue
        m = UNKNOWN.search(line)
        if m and m.group(1).replace("''", "'") in live:
            name = m.group(1).replace("''", "'")
            bad.append(f"  {path}:{i + 1}: {name} is UnknownFunction, though line "
                       f"{live[name]} registered it")

if bad:
    print("check-expected-udf-calls: an expected file records a call to a registered")
    print("  Cypher function as UnknownFunction:")
    print("\n".join(bad))
    print("Fix: the call must reach the function; correct the registration or the")
    print("lookup, then record the answer it returns.")
    sys.exit(1)
print(f"check-expected-udf-calls: OK ({len(files)} expected files)")
PY
