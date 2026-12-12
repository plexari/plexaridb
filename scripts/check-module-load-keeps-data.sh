#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-module-load-keeps-data.sh -- loading a module again keeps the rows
# its tables hold.
#
# CREATE EXTENSION plexaridb runs the default modules of sql/modules/ once,
# in a database that has none of their objects.  The same files also run
# against a database that already holds them: scripts/load_runtime_modules.sh
# reloads the default modules with PDB_RELOAD_DEFAULT_MODULES=1 and loads
# the optional modules as often as it is asked to, and an extension update
# script built from a module file does the same.  A top-level statement that drops a table,
# truncates it, deletes from it or drops with CASCADE runs on every such
# load and takes the user's rows with it: a module that began with
# DROP TABLE IF EXISTS pdb_ttl_policies CASCADE would lose every TTL
# policy on each reload.  A module creates what is absent (CREATE TABLE IF
# NOT EXISTS, CREATE OR REPLACE) and leaves what is there.
#
# Statements inside a function body are not top level and are not read
# here: a function that deletes rows does so when it is called.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob, re, sys
sys.path.insert(0, "tools")
from sql_aware_delete import find_statements, strip_leading

BAD = re.compile(r"(DROP\s+(?:TABLE|SCHEMA|MATERIALIZED\s+VIEW)\b|TRUNCATE\b|DELETE\s+FROM\b|"
                 r"DROP\s+\w+(?:\s+\w+)?\s+(?:IF\s+EXISTS\s+)?[^;]*\bCASCADE\b)", re.I)
files = sorted(glob.glob("sql/modules/**/*.sql", recursive=True))
bad, n = [], 0
for path in files:
    text = open(path, encoding="utf-8", errors="replace").read()
    for start, end, stmt in find_statements(text):
        body = strip_leading(stmt)
        n += 1
        m = BAD.match(body)
        if m:
            line = text.count("\n", 0, start + stmt.find(body[:20])) + 1
            bad.append(f"  {path}:{line}: {' '.join(body.split())[:90]}")
if len(files) < 10 or n < 1000:
    print(f"check-module-load-keeps-data: the tree looks empty to this rule ({len(files)} files, "
          f"{n} statements): a glob or the lexer broke")
    sys.exit(1)
if bad:
    print("check-module-load-keeps-data: a module statement that removes rows on every load:")
    print("\n".join(bad))
    print("Create what is absent instead (CREATE ... IF NOT EXISTS, CREATE OR REPLACE).")
    sys.exit(1)
print(f"check-module-load-keeps-data: OK ({len(files)} module files, {n} top-level statements, "
      "none dropping, truncating or deleting)")
PY
