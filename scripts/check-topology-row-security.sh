#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-topology-row-security.sh -- row security on a topology graph's source
# hides nodes and relationships at every reader, and no sync runs under it.
#
# THE CLASS
#
# A topology graph keeps its nodes' values in source tables, and a policy on a
# source hides rows.  For a role it restricts, a hidden row's node must be no
# node to any reader: a relationship row made without judging its ends, a
# store reader that answers without declining, or a sync that reads the
# source as that role and tombstones what it cannot see would each show,
# count or destroy what the policy hides.
#
# THE RULE
#
#   - graph_tam.c: every relationship row is made by pdb_tam_edge_row, which
#     judges both ends; a direct pdb_tam_fill_slot call is allowed only in a
#     function listed in FILL_EXEMPT, with its reason.  The payload rows'
#     wrappers return through pdb_tam_payload_judged, and the node post-step
#     asks pdb_external_restricted.
#   - The store's gates decline on it: pdb_row_security_restricts asks
#     pdb_topology_restricts before its superuser return (a definer function a
#     superuser owns runs for a restricted caller); cypher_visibility_build,
#     pdb_external_key_ids and the build ask it too.
#   - No source is read before the statement's graph is asked:
#     pdb_tam_node_external asks pdb_tam_columns_scope_graph before it reads
#     values (another graph's node, which the membership join will drop, is
#     not read; tam_columns.c proves that graph through a Gather, matches a
#     parallel scan's restored snapshot to its execution, and hands the
#     leader's proven graph to its workers), and ext_read_rows asks
#     ext_keys_readable before it reads as
#     the caller (a restricted role not granted a source sees none of it,
#     rather than an error from a node no filter has reached yet).
#   - Every SQL function in the mapped-graph files that writes the node map,
#     the nodes or the relationships resolves its source through
#     _pdb_mapped_source_rel, which asks _pdb_mapped_source_whole, unless
#     listed in SYNC_EXEMPT with its reason; the C registration asks
#     source_whole_or_refuse.
#
# Presence and order within a function, not each path through it.  The path
# rule is the regress test plexaridb_topology_rls and the isolation spec
# topology_rls, which compare every read of a restricted role with what plain
# SQL on the sources shows it.  pdb_row_security_confines (the confined
# session) is a separate predicate about the graph's own tables and is not
# held here.

set -euo pipefail
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT" <<'PY'
import re
import sys

root = sys.argv[1]

FILL_EXEMPT = {
    "pdb_tam_fill_slot": "the definition",
    "pdb_tam_edge_row": "the judged builder itself",
    "pdb_tam_tuple_lock": "re-reads, for its lock, a row the caller fetched through pdb_tam_edge_row",
    "pdb_tam_scan_analyze_next_tuple": "ANALYZE's sample: statistics, which PostgreSQL also keeps "
                                       "for tables under row security",
}
SYNC_EXEMPT = {
    "pdb_mapped_graph_drop": "removes what registration added and reads no source",
    "_pdb_mapped_mappings_forget": "removes what registration added for some mappings "
                                     "(a dropped or unregistered source) and reads no source",
}

errors = []


def functions(src):
    """Top-level C functions: name at column 0, body from '{' to '}' at column 0."""
    out = {}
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
                out[m.group(1)] = (i + 1, "\n".join(lines[j:k + 1]))
                i = k
        i += 1
    return out


def body_before(body, first, second):
    a = body.find(first)
    b = body.find(second)
    return a >= 0 and (b < 0 or a < b)


tam_path = "src/engine/tam/graph_tam.c"
tam = functions(open(f"{root}/{tam_path}", encoding="utf-8").read())
for name, (line, body) in tam.items():
    if re.search(r'\bpdb_tam_fill_slot\s*\(', body) and name not in FILL_EXEMPT:
        errors.append(f"{tam_path}:{line}: {name} makes a relationship row with pdb_tam_fill_slot, "
                      "not pdb_tam_edge_row, so row security on a source does not judge its ends")
for name in FILL_EXEMPT:
    if name not in tam:
        errors.append(f"{tam_path}: FILL_EXEMPT names {name}, which no longer exists")
    elif name not in ("pdb_tam_fill_slot",) and \
            not re.search(r'\bpdb_tam_fill_slot\s*\(', tam[name][1]):
        errors.append(f"{tam_path}: FILL_EXEMPT names {name}, which no longer calls pdb_tam_fill_slot")
if "pdb_tam_edge_row" in tam and not body_before(tam["pdb_tam_edge_row"][1],
                                                 "pdb_tam_judge_node", "pdb_tam_fill_slot"):
    errors.append(f"{tam_path}: pdb_tam_edge_row fills the slot before it judges the ends")
for name in ("pdb_tam_payload_row", "pdb_tam_payload_row_staged"):
    if name not in tam or "pdb_tam_payload_judged" not in tam[name][1]:
        errors.append(f"{tam_path}: {name} does not return through pdb_tam_payload_judged")
if "pdb_tam_node_external" not in tam or \
        "pdb_external_restricted" not in tam["pdb_tam_node_external"][1]:
    errors.append(f"{tam_path}: pdb_tam_node_external does not ask pdb_external_restricted")
elif not body_before(tam["pdb_tam_node_external"][1], "pdb_tam_columns_scope_graph(",
                     "pdb_tam_external_ahead("):
    errors.append(f"{tam_path}: pdb_tam_node_external reads a source before it asks "
                  "pdb_tam_columns_scope_graph, so another graph's node is read")

col_path = "src/engine/tam/tam_columns.c"
col = functions(open(f"{root}/{col_path}", encoding="utf-8").read())
passes = col.get("col_scope_passes", (0, ""))[1]
if "case T_Gather:" not in passes or "case T_GatherMerge:" not in passes:
    errors.append(f"{col_path}: col_scope_passes does not pass rows through a Gather, so a node "
                  "scan under one is never proven scoped and reads every graph's source")
scope = col.get("pdb_tam_columns_scope_graph", (0, ""))[1]
if "col_snap_same(" not in scope or "IsInParallelMode()" not in scope:
    errors.append(f"{col_path}: pdb_tam_columns_scope_graph does not match a parallel scan's "
                  "restored snapshot to its execution, so a worker's scan reads every graph's source")
if "col_note_leader_scope(" not in col.get("col_ExecutorRun", (0, ""))[1]:
    errors.append(f"{col_path}: col_ExecutorRun does not hand the leader's proven graph to its "
                  "workers (plexaridb.parallel_leader_scope)")
if "col_leader_scope" not in col.get("col_ExecutorStart", (0, ""))[1]:
    errors.append(f"{col_path}: a parallel worker's frame does not take its leader's proven graph")

ext_path = "src/engine/tam/tam_external.c"
ext = functions(open(f"{root}/{ext_path}", encoding="utf-8").read())
if "ext_read_rows" not in ext or not body_before(ext["ext_read_rows"][1], "ext_keys_readable(",
                                                 "ext_source_run(m, caller"):
    errors.append(f"{ext_path}: ext_read_rows reads as the caller before it asks "
                  "ext_keys_readable, so a restricted role is refused for a source no "
                  "filter has reached")

GATES = [
    ("src/engine/storage/plexaridb.c", "pdb_row_security_restricts", "superuser()"),
    ("src/query/cypher/cypher_visibility.c", "cypher_visibility_build", None),
    ("src/engine/tam/tam_external.c", "pdb_external_key_ids", None),
    ("src/engine/csr/graph_store.c", "graph_store_build_pg", None),
]
for path, fn, before in GATES:
    fs = functions(open(f"{root}/{path}", encoding="utf-8").read())
    if fn not in fs:
        errors.append(f"{path}: {fn} not found")
        continue
    body = fs[fn][1]
    if "pdb_topology_restricts()" not in body:
        errors.append(f"{path}: {fn} does not ask pdb_topology_restricts()")
    elif before and not body_before(body, "pdb_topology_restricts()", before):
        errors.append(f"{path}: {fn} asks pdb_topology_restricts() only after {before}")

reg_path = "src/engine/storage/mapped_graph_register.c"
reg = functions(open(f"{root}/{reg_path}", encoding="utf-8").read())
for fn in ("vgraph_create_internal", "vgraph_add_relation_internal"):
    if fn not in reg or "source_whole_or_refuse" not in reg[fn][1]:
        errors.append(f"{reg_path}: {fn} syncs a source without source_whole_or_refuse")

WRITES = re.compile(r'\b(?:INSERT INTO|DELETE FROM|UPDATE)\s+'
                    r'(?:pdb_mapped_node_map|pdb_nodes|pdb_edges_topology)\b')
seen = set()
for path in ("sql/extension/012_mapped_graph.sql",
             "sql/extension/016_mapped_graph_incremental.sql"):
    src = open(f"{root}/{path}", encoding="utf-8").read()
    for m in re.finditer(r'CREATE OR REPLACE FUNCTION (\w+)\(.*?\$\$(.*?)\$\$', src, re.S):
        name, body = m.group(1), m.group(2)
        if not WRITES.search(body):
            continue
        seen.add(name)
        if name in SYNC_EXEMPT:
            continue
        if "_pdb_mapped_source_rel(" not in body:
            line = src.count("\n", 0, m.start()) + 1
            errors.append(f"{path}:{line}: {name} writes the graph from a source without "
                          "_pdb_mapped_source_rel, so a restricted role's sync would "
                          "drop what its policy hides")
resolver = re.search(r'CREATE OR REPLACE FUNCTION _pdb_mapped_source_rel\(.*?\$\$(.*?)\$\$',
                     open(f"{root}/sql/extension/012_mapped_graph.sql", encoding="utf-8").read(), re.S)
if not resolver or "_pdb_mapped_source_whole(" not in resolver.group(1):
    errors.append("sql/extension/012_mapped_graph.sql: _pdb_mapped_source_rel does not ask "
                  "_pdb_mapped_source_whole, so no sync refuses a restricted role")
for name in SYNC_EXEMPT:
    if name not in seen:
        errors.append(f"SYNC_EXEMPT names {name}, which no longer writes the graph")

if errors:
    print("check-topology-row-security: row security on a topology graph's source may not hide "
          "what it must:")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print("check-topology-row-security: OK -- every relationship row judged, every store gate "
      "declines, every sync refuses a restricted role")
PY
