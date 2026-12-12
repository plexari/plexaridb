#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-key-order-collation.sh -- property keys are ordered by code point.
#
# THE CLASS
#
# An aggregate or result ordered by a property key under the database's
# default collation answers differently in databases with different
# locales: apoc.map.keys and apoc.map.sortedProperties would return
# ["c", "_id_", "_ID", ...] under en_US.UTF-8 and ["_ID", "__x", ...]
# under C (Neo4j compares keys by code point), and the md5 fingerprints
# of the duplicate finders would change with the locale.
#
# THE RULE
#
#   In the tracked SQL (sql/, enterprise/, generated files
#   aside), outside comments, an ORDER BY whose first key is a column
#   named key (key, kv.key, k.key, ...) carries COLLATE "C".  The text of
#   COMMENT ON is prose and not read; other string literals are, since
#   they may be dynamic SQL.
# test/sql/plexaridb_cypher_functions.sql records the code-point order;
# check-regress-locale.sh keeps the regress databases on one collation.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

files = [f for f in subprocess.run(
    ["git", "ls-files", "sql/*.sql", "enterprise/*.sql"],
    capture_output=True, text=True, check=True).stdout.split()
    if "/versions/" not in f and "/generated/" not in f]


def strip_sql(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    s = re.sub(r"--[^\n]*", lambda m: " " * len(m.group(0)), s)
    # COMMENT ON ... IS '...' is prose; other literals may be dynamic SQL.
    return re.sub(r"COMMENT ON\b.*?\bIS\s+'(?:[^']|'')*'", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  s, flags=re.S | re.I)


pat = re.compile(r"ORDER BY\s+(?:\w+\.)?key\b(?!\s+COLLATE\s+\"C\")", re.I)
bad = []
for path in files:
    text = strip_sql(open(path, encoding="utf-8", errors="replace").read())
    for m in pat.finditer(text):
        bad.append(f"{path}:{text.count(chr(10), 0, m.start()) + 1}: {m.group(0)}")
if bad:
    print('check-key-order-collation: FAIL -- a key ordering without COLLATE "C"')
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-key-order-collation: OK ({len(files)} files)")
PY
