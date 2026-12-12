#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-mapped-write-sites.sh -- every Cypher write to the graph tables
# meets a mapped graph's rule before it writes.
#
# THE CLASS
#
# A Cypher write path that changes pdb_nodes or the edge tables without first
# asking whether the node belongs to a registered graph.  A copying graph's
# node written there is lost at the next refresh; a topology graph's node
# keeps its values in its source table, so a property write must go there
# (topology_props_write) instead.  A write path without the check is
# stopped, if at all, only by the access method's refusal.
#
# THE RULE
#
# In src/query/cypher/cypher_exec_mutate.c, every function whose SQL writes
# a graph table is listed here:
#   - GUARDED: it calls topology_props_write, a reject_mapped_* guard or
#     pdb_external_graph before its first write;
#   - INSERT_BUILDERS: it builds an insert, which the access method refuses
#     in a topology graph (pdb_tam_refuse_external);
# and every function that calls an insert builder is in INSERT_CALLERS.  A
# new writing function, or a new caller of a builder, fails until it is
# classified, and a listed one that stopped writing fails as stale.
#
# The check reads presence and order within a function, not each path
# through it.  The path-level rule is the regress test
# plexaridb_topology_writes, which writes every Cypher form to a topology
# node: an unguarded path meets the access method's refusal and fails.

set -euo pipefail
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT" <<'PY'
import re
import sys

root = sys.argv[1]
path = "src/query/cypher/cypher_exec_mutate.c"
src = open(f"{root}/{path}", encoding="utf-8").read()

GUARDED = {
    "exec_delete", "exec_set_property_rows", "exec_set_labels", "exec_remove_property",
    "exec_remove_labels", "apply_remove_property_inline", "apply_set_labels_inline",
    "apply_set_property_inline", "set_rows_batch",
}
INSERT_BUILDERS = {
    "cypher_node_insert", "cypher_edge_insert_sql", "create_node_batch_statement",
    "create_edge_batch_statement",
}
INSERT_CALLERS = {
    "create_node_insert_row", "exec_merge_node", "cypher_edge_insert",
    "create_node_batch_statement_run", "create_edge_batch_insert",
}

WRITE = re.compile(r'"[^"\n]*\b(?:UPDATE|INSERT INTO|DELETE FROM)\s+'
                   r'(?:pdb_nodes|pdb_node_graphs|pdb_edges_topology|pdb_edge_scope|'
                   r'pdb_edge_payload|pdb_edges|%s)\b')
GUARD = re.compile(r'\b(?:topology_props_write|reject_mapped_synced_write|'
                   r'reject_mapped_edge_write|pdb_external_graph)\s*\(')
CALL = re.compile(r'\b(' + '|'.join(sorted(INSERT_BUILDERS)) + r')\s*\(')

# Top-level functions: a name at column 0 followed by '(', and a body from a
# '{' at column 0 to the next '}' at column 0.
funcs = {}
lines = src.split("\n")
i = 0
while i < len(lines):
    m = re.match(r'^([A-Za-z_]\w*)\s*\(', lines[i])
    if m and not lines[i].rstrip().endswith(";"):
        j = i
        while j < len(lines) and lines[j] != "{" and not lines[j].rstrip().endswith(";"):
            j += 1
        if j < len(lines) and lines[j] == "{":
            k = j + 1
            while k < len(lines) and lines[k] != "}":
                k += 1
            funcs[m.group(1)] = (i + 1, "\n".join(lines[j:k + 1]))
            i = k
    i += 1

bad = []
writers = set()
callers = set()
for name, (line, body) in funcs.items():
    w = WRITE.search(body)
    if w:
        writers.add(name)
        if name in INSERT_BUILDERS:
            pass
        elif name in GUARDED:
            g = GUARD.search(body)
            if g is None or g.start() > w.start():
                bad.append(f"{path}:{line}: {name} writes a graph table before it asks whether "
                           f"the node is a mapped graph's (topology_props_write or a "
                           f"reject_mapped_* guard first)")
        else:
            bad.append(f"{path}:{line}: {name} writes a graph table and is not classified: "
                       f"guard it and list it in GUARDED, or list it in INSERT_BUILDERS")
    if name not in INSERT_BUILDERS and CALL.search(body):
        callers.add(name)
        if name not in INSERT_CALLERS:
            bad.append(f"{path}:{line}: {name} calls an insert builder and is not in "
                       f"INSERT_CALLERS: a create path in a topology graph must be classified")

for name in sorted((GUARDED | INSERT_BUILDERS) - writers):
    bad.append(f"{name} is listed as a writer and no longer writes a graph table: "
               f"update this check")
for name in sorted(INSERT_CALLERS - callers):
    bad.append(f"{name} is listed as an insert caller and no longer calls a builder: "
               f"update this check")

if bad:
    print("check-mapped-write-sites: a Cypher write is not classified against mapped graphs:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-mapped-write-sites: OK ({len(writers)} writing functions, "
      f"{len(callers)} insert callers)")
PY
