#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-mapped-key-text.sh -- a mapped graph's key text has one
# spelling.
#
# THE CLASS
#
# A mapped graph matches a change to its node by the text of the source
# row's key.  The change triggers, the WAL apply worker and the sync each
# write that text, by different means (jsonb, the type's output function, a
# cast to text) and under different settings.  For a key type whose text
# the three spell differently (a timestamp, a char(n)), a deleted row keeps
# its node.  Registration admits only key types all three spell alike
# (_pdb_mapped_key_type_ok, 012_mapped_graph.sql), and the regress test
# plexaridb_mapped_graph checks every admitted type under hostile
# settings.
#
# THE RULE
#
# 1. Every registration that inserts a node mapping calls the key-type gate:
#    each SQL function whose body inserts a 'node' row into
#    pdb_mapped_graph_mappings names _pdb_mapped_key_types_stable or
#    _pdb_mapped_key_type_ok, and each C file that does names
#    _pdb_mapped_key_types_stable.
# 2. Key text is written only by the writers listed below.  A new INSERT
#    into pdb_mapped_change_log or pdb_mapped_node_map is a new writer:
#    make it spell the key through _pdb_vchange_key_expr or
#    _pdb_composite_pk_expr, check it against the spelling test in
#    plexaridb_mapped_graph, then list it here.
#
# Teeth: scripts/check-rule-teeth.sh (a registration without the gate, an
# unlisted writer).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import glob, re, sys

WRITERS = {
    # (file, table): how many INSERTs into it the file holds
    ("sql/extension/012_mapped_graph.sql", "pdb_mapped_node_map"): 2,
    ("sql/extension/016_mapped_graph_incremental.sql", "pdb_mapped_node_map"): 1,
    ("sql/extension/016_mapped_graph_incremental.sql", "pdb_mapped_change_log"): 3,
    ("src/engine/storage/mapped_graph_register.c", "pdb_mapped_node_map"): 1,
    ("src/engine/wal/pdb_wal_apply_worker.c", "pdb_mapped_change_log"): 1,
    # The restore copies the key text the dumped database's writers above
    # spelled, unchanged, from the dump.
    ("src/engine/storage/graph_dump.c", "pdb_mapped_node_map"): 1,
    ("src/engine/storage/graph_dump.c", "pdb_mapped_change_log"): 1,
}
GATES = ("_pdb_mapped_key_types_stable", "_pdb_mapped_key_type_ok")

sql_files = sorted(glob.glob("sql/extension/*.sql") + glob.glob("sql/modules/**/*.sql", recursive=True))
c_files = sorted(glob.glob("src/**/*.c", recursive=True) + glob.glob("enterprise/src/**/*.c", recursive=True))

def code(path):
    """The file's text with its comments blanked: a comment naming a table
    writes nothing."""
    text = open(path, encoding="utf-8").read()
    if path.endswith(".c"):
        return re.sub(r"/\*.*?\*/|//[^\n]*", " ", text, flags=re.S)
    return re.sub(r"--[^\n]*", " ", text)

problems = []
found = {}
ins = re.compile(r"INSERT\s+INTO\s+(?:plexaridb\.)?(pdb_mapped_change_log|pdb_mapped_node_map)\b", re.I)
for path in sql_files + c_files:
    text = code(path)
    for m in ins.finditer(text):
        found[(path, m.group(1))] = found.get((path, m.group(1)), 0) + 1
for key in sorted(set(found) | set(WRITERS)):
    have, want = found.get(key, 0), WRITERS.get(key, 0)
    if have != want:
        problems.append(f"{key[0]} holds {have} INSERT(s) into {key[1]}, and the list of key-text "
                        f"writers says {want}")

for path in sql_files:
    text = code(path)
    parts = re.split(r"(?=CREATE\s+OR\s+REPLACE\s+FUNCTION\s)", text)
    for part in parts:
        m = re.match(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+([\w.]+)", part)
        if not m:
            continue
        for ins_m in re.finditer(r"INSERT\s+INTO\s+pdb_mapped_graph_mappings\b(.{0,1200}?);", part, re.S | re.I):
            if re.search(r"VALUES\s*\([^;]*?'node'", ins_m.group(1), re.S) and not any(g in part for g in GATES):
                problems.append(f"{path}: {m.group(1)} registers a node mapping without the key-type "
                                f"gate (_pdb_mapped_key_types_stable)")
for path in c_files:
    text = code(path)
    if re.search(r"INSERT INTO pdb_mapped_graph_mappings[^;]*?'node'", text, re.S) \
            and "_pdb_mapped_key_types_stable" not in text:
        problems.append(f"{path} registers a node mapping without the key-type gate "
                        f"(_pdb_mapped_key_types_stable)")

if problems:
    print("check-mapped-key-text: a mapped graph's key text could get a second spelling:")
    for p in problems:
        print("  " + p)
    sys.exit(1)
print(f"check-mapped-key-text: OK ({sum(WRITERS.values())} key-text writers listed, "
      "every node registration gated)")
PY
