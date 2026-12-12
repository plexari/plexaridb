#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-topology-ddl.sh -- every kind of DDL on a topology graph's source
# tables has its case, and every source a registration writes is anchored.
#
# THE CLASS
#
# A topology graph reads its values from tables whose catalog entries know
# nothing of it.  A DROP, a DROP COLUMN, a type change or a rename on one of
# them was accepted silently: a dropped source kept serving its nodes and
# counts, and a dropped column failed every read of the label with the text
# of a generated query.  Each source now has an anchor, a view in
# plexaridb_sources that holds PostgreSQL to the columns the graph reads, and
# the event triggers follow what CASCADE and a rename do.  A kind of DDL
# nobody tried, or a registration path that writes a mapping without making
# the anchor, brings the silence back.
#
# THE RULE
#
#   1. Each case below is marked "-- ddl: <case>" in
#      test/sql/plexaridb_topology_ddl.sql, that file marks no case the list
#      does not name, and a schedule runs it.  A new kind of source DDL is
#      added here and given its case.
#   2. Every SQL function in sql/extension/ that inserts into
#      pdb_mapped_graph_mappings calls _pdb_mapped_anchor_set, unless it
#      is listed in COPY_ONLY with its reason; so does the C relation
#      registration in mapped_graph_register.c.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

CASES = [
    "drop-table", "drop-table-cascade", "drop-column", "drop-column-cascade-property",
    "drop-column-cascade-key", "drop-column-cascade-foreign-key", "alter-column-type",
    "rename-column", "rename-table", "drop-anchor", "release-bind", "unregister",
    "truncate", "partition", "drop-schema-cascade", "event-triggers-off",
    "orphaned-anchor", "not-owner", "graph-drop",
]
# Functions that write a mapping and need no anchor, with the reason.
COPY_ONLY = {
    "pdb_mapped_graph_create": "registers a copying graph's node source, which keeps its own rows",
}
TEST = "test/sql/plexaridb_topology_ddl.sql"
errors = []

try:
    text = open(TEST).read()
except OSError:
    errors.append(f"{TEST} is missing")
    text = ""
marks = set(re.findall(r"^-- ddl: (\S+)\s*$", text, re.M))
for c in CASES:
    if c not in marks:
        errors.append(f"case {c} has no case in {TEST} (mark it '-- ddl: {c}')")
for m in sorted(marks - set(CASES)):
    errors.append(f"{TEST} marks case {m}, which the list in scripts/check-topology-ddl.sh does not name")
scheduled = any(re.search(r"^test:.*\bplexaridb_topology_ddl\b", open(f).read(), re.M)
                for f in glob.glob("test/schedule/*.schedule"))
if not scheduled:
    errors.append("no schedule in test/schedule/ runs plexaridb_topology_ddl")

for path in sorted(glob.glob("sql/extension/*.sql")):
    src = open(path).read()
    # A function's text runs to the next function's definition.
    for chunk in src.split("CREATE OR REPLACE FUNCTION")[1:]:
        m = re.match(r"\s+([a-z_0-9]+)\s*\(", chunk)
        if not m:
            continue
        name, body = m.group(1), chunk
        if "INSERT INTO pdb_mapped_graph_mappings" not in body:
            continue
        if name in COPY_ONLY:
            continue
        if "_pdb_mapped_anchor_set(" not in body:
            errors.append(f"{path}: {name} writes a mapping and makes no anchor "
                          "(call _pdb_mapped_anchor_set, or list it in COPY_ONLY with its reason)")

c_path = "src/engine/storage/mapped_graph_register.c"
c_src = open(c_path).read()
if "_pdb_mapped_anchor_set(" not in c_src:
    errors.append(f"{c_path}: the C relation registration writes a mapping and makes no anchor")

if errors:
    print("check-topology-ddl: FAIL")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print(f"check-topology-ddl: OK ({len(CASES)} cases marked; every mapping writer anchors its source)")
PY
