#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-mapped-default-skip.sh -- the write guards' default-graph skip
# rests on a refusal that is there.
#
# THE CLASS
#
# The guards that keep a write off a row a mapped graph copies (the
# Cypher ones in cypher_exec_mutate.c, the triggers in
# 027_mapped_write_guard.sql) return at once for graph 1, so a write to
# the default graph costs one integer comparison and no lookup.  That is
# safe only while graph 1 holds no copying registration.  It once could:
# registering a copying source over the default graph was accepted, every
# guard skipped its rows, and a Cypher or SQL write to them succeeded and
# was undone by the next refresh.
#
# THE RULE
#
# 1. _pdb_mapped_storage_guard in 012_mapped_graph.sql, which every
#    writer of pdb_mapped_graph_mappings meets, refuses a node mapping on
#    graph 1 whose storage is not 'topology'.
# 2. The skips are counted per file: a new one fails until it is counted
#    here, so whoever adds one reads why it is safe.
# 3. Each skip has a comment within the lines above it that names 012,
#    where the refusal it rests on lives.
# 4. A guard trigger in 027 that fires on UPDATE and skips by a WHEN clause
#    names OLD in it: a WHEN that reads NEW alone lets a copied row be moved
#    onto graph 1, where every guard skips it, and then written.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${1:-$ROOT}"

python3 -I - <<'PY'
import re, sys

GUARD_FILE = "sql/extension/012_mapped_graph.sql"
SKIPS = {
    "src/query/cypher/cypher_exec_mutate.c": 2,
    "sql/extension/027_mapped_write_guard.sql": 9,
}
SKIP = re.compile(r"graph_id\s*(?:<=\s*1|>\s*1)\b")
WINDOW = 16

bad = []

text = open(GUARD_FILE, encoding="utf-8").read()
m = re.search(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+_pdb_mapped_storage_guard\(\).*?\$\$(.*?)\$\$",
              text, re.S | re.I)
body = re.sub(r"--[^\n]*", "", m.group(1)) if m else ""
if not re.search(r"NEW\.mapping_type\s*=\s*'node'\s+AND\s+NEW\.graph_id\s*=\s*1\s+"
                 r"AND\s+NEW\.storage\s+IS\s+DISTINCT\s+FROM\s+'topology'\s+THEN\s+RAISE", body, re.I):
    bad.append(f"  {GUARD_FILE}: _pdb_mapped_storage_guard does not refuse a copying "
               "node mapping on graph 1 (NEW.mapping_type = 'node' AND NEW.graph_id = 1 "
               "AND NEW.storage IS DISTINCT FROM 'topology' THEN RAISE)")

def is_comment(path, line):
    s = line.strip()
    if path.endswith(".sql"):
        return s.startswith("--")
    return s.startswith("/*") or s.startswith("*") or s.startswith("//")

for path, want in SKIPS.items():
    lines = open(path, encoding="utf-8").read().split("\n")
    found = []
    for i, line in enumerate(lines):
        if is_comment(path, line):
            continue
        code = line.split("--", 1)[0] if path.endswith(".sql") else line.split("/*", 1)[0]
        if SKIP.search(code):
            found.append(i)
    if len(found) != want:
        bad.append(f"  {path}: {len(found)} default-graph skips, {want} counted in "
                   "scripts/check-mapped-default-skip.sh")
    for i in found:
        above = [l for l in lines[max(0, i - WINDOW):i] if is_comment(path, l)]
        if not any("012" in l for l in above):
            bad.append(f"  {path}:{i + 1}: a default-graph skip with no comment above it "
                       "naming 012, whose refusal makes it safe")

GUARDS = "sql/extension/027_mapped_write_guard.sql"
gtext = re.sub(r"--[^\n]*", "", open(GUARDS, encoding="utf-8").read())
update_triggers = 0
for m in re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?(?:CONSTRAINT\s+)?TRIGGER\s+(\w+)\s+"
                     r"(?:BEFORE|AFTER)\s+([\w\s,]+?)\s+ON\s+[\w.\"]+\s+FOR\s+EACH\s+ROW"
                     r"(?:\s+WHEN\s*\((.*?)\))?\s+EXECUTE", gtext, re.S | re.I):
    name, events, when = m.group(1), m.group(2).upper(), m.group(3)
    if "UPDATE" in events.split():
        update_triggers += 1
    if "UPDATE" in events.split() and when is not None and \
            not re.search(r"\bOLD\.graph_id\b", when, re.I):
        bad.append(f"  {GUARDS}: trigger {name} fires on UPDATE with WHEN ({when.strip()}), "
                   "which reads NEW alone: a row moved onto graph 1 skips it")

if update_triggers < 2:
    bad.append(f"  {GUARDS}: {update_triggers} guard triggers firing on UPDATE found, at least 2 "
               "expected: the pattern no longer reads the file")

if bad:
    print("check-mapped-default-skip: a write guard skips graph 1 without the refusal")
    print("  that makes the skip safe, or a skip is new or unexplained:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-mapped-default-skip: OK ({sum(SKIPS.values())} skips, the graph-1 refusal in place)")
PY
