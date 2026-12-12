#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-sql-concat-json-precedence.sh -- a JSON field read concatenated into
# text is parenthesized.
#
# THE CLASS
#
# PostgreSQL gives || and the JSON operators -> and ->> one precedence and
# reads them left to right, so 'a' || j->>'k' is ('a' || j)->>'k': the
# concatenation runs first, on the whole document, and the statement fails
# ("operator does not exist: text ->> unknown") or reads a field of the
# wrong value -- only on the path that builds the text, which a test that
# never takes that path does not see.
#
# THE RULE
#
# In every tracked .sql file (the generated install script aside: it is a
# copy of sql/extension/), outside comments, no || is followed by a name,
# a dotted name or a call and then -> or ->>.  Write ('a' || (j->>'k')).
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import re, subprocess, sys

files = [f for f in subprocess.run(["git", "ls-files", "*.sql"], capture_output=True,
                                   text=True, check=True).stdout.split("\n")
         if f and not f.startswith("sql/extension/versions/")]
TRAP = re.compile(r"\|\|\s*[A-Za-z_][\w.]*(?:\s*\([^()]*\))?\s*->")
bad = []
for f in files:
    for n, line in enumerate(open(f, encoding="utf-8", errors="replace"), 1):
        code = line.split("--", 1)[0]
        if TRAP.search(code):
            bad.append(f"  {f}:{n}: {line.strip()}")
if bad:
    print("check-sql-concat-json-precedence: || binds before -> and ->>, so the "
          "concatenation runs first; parenthesize the field read:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-sql-concat-json-precedence: OK ({len(files)} files)")
PY
