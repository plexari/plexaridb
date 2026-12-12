#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-node-props-primitive.sh -- the store's node property primitive never
# stages a version its node's row readers read past.
#
# THE CLASS
#
# The delta holds a node written since the last build as a whole record
# (in a database never built, that is every node).  A property write that
# stages a separate property version beside such a record splits the node
# in two: the row readers read the record, so SQL and Cypher show the old
# properties, while pdb_node_props_read and the constraint keys follow the
# version.  One node then gives two answers, and a uniqueness check treats
# the old value as free.
#
# THE RULE (src/engine/csr/graph_store.c)
#
#  1. pdb_node_props_write and pdb_node_props_delete ask
#     graph_store_node_held_as_record first and, when it answers true, write
#     the row through gs_node_props_update_row (the access method's UPDATE)
#     and return, before any graph_store_node_props_write (the staged
#     version, for a base node only).
#  2. gs_node_props_update_row runs an UPDATE of pdb_nodes.
#  3. pdb_node_props_read reads the node's record (graph_store_node_record)
#     before its version (graph_store_node_props).
#
# A SET over many rows writes versions too (set_rows_versions), past every
# trigger and the update's own lock and recheck, so its order is held here:
#
#  4. graph_store_node_version_stage is called only from
#     pdb_tam_node_versions_write (src/engine/tam/graph_tam.c), which first
#     refuses a key any constraint names.
#  5. pdb_tam_node_versions_prepare takes each node's lock, then asks
#     graph_store_view_node_changed_since, then reads each node
#     (pdb_tam_node_version_read), which asks whether the delta holds it as a
#     record (graph_store_node_record) before it reads its container
#     (graph_store_node_props_jsonb).
#  6. set_rows_versions (src/query/cypher/cypher_exec_mutate.c) opens the
#     node table with RowExclusiveLock before pdb_tam_node_versions_gate, and
#     calls pdb_tam_node_versions_prepare before pdb_tam_node_versions_write;
#     nothing else in the tree calls _write.
#  7. The UNWIND MERGE ... SET operator (merge_batch_operator) takes the
#     MERGE's pattern locks (cypher_merge_lock_all) before it looks up any
#     key (pdb_graph_constraints_key_nodes_each), and both before its one write,
#     set_rows_versions; it writes through nothing else (no statement, no
#     insert).  set_rows_versions asks set_versions_match, the proof that each
#     node is the one its key named, after the prepare and before the write.
#
# The regress tests plexaridb_node_props (its sections 5b and 6b) and
# plexaridb_cypher_constraints hold the readers to one answer.  Pass a repository root to check another tree.
# Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

F = "src/engine/csr/graph_store.c"
raw = open(F, encoding="utf-8").read()
t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)


def body(name):
    m = re.search(r"^" + name + r"\(([^;{]*?)\)\s*\{", t, re.M)
    if not m:
        return None
    depth, j = 0, m.end() - 1
    while j < len(t):
        depth += {"{": 1, "}": -1}.get(t[j], 0)
        if depth == 0:
            break
        j += 1
    return t[m.end():j]


bad = []
for fn in ("pdb_node_props_write", "pdb_node_props_delete"):
    b = body(fn)
    if b is None:
        bad.append(f"{F}: {fn} is gone")
        continue
    held = re.search(r"if\s*\(\s*graph_store_node_held_as_record\(node_id\)\s*\)\s*\{\s*"
                     r"gs_node_props_update_row\(node_id,[^;]*\);\s*PG_RETURN_VOID\(\);\s*\}", b)
    staged = b.find("graph_store_node_props_write(")
    if not held or staged < 0 or held.start() > staged:
        bad.append(f"{F}: {fn} must write a node the delta holds as a record through "
                   "gs_node_props_update_row, before any staged version")
u = body("gs_node_props_update_row")
if u is None or not re.search(r'"UPDATE %s SET properties = \$2 WHERE node_id = \$1"', u):
    bad.append(f"{F}: gs_node_props_update_row must update the row of pdb_nodes")
r = body("pdb_node_props_read")
if r is None:
    bad.append(f"{F}: pdb_node_props_read is gone")
else:
    rec, ver = r.find("graph_store_node_record("), r.find("graph_store_node_props(")
    if rec < 0 or ver < 0 or rec > ver:
        bad.append(f"{F}: pdb_node_props_read must read the node's record before its version")


def body_in(text, name):
    m = re.search(r"^" + name + r"\(([^;{]*?)\)\s*\{", text, re.M)
    if not m:
        return None
    depth, j = 0, m.end() - 1
    while j < len(text):
        depth += {"{": 1, "}": -1}.get(text[j], 0)
        if depth == 0:
            break
        j += 1
    return text[m.end():j]


def strip(path):
    raw = open(path, encoding="utf-8").read()
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)


import glob
T, M = "src/engine/tam/graph_tam.c", "src/query/cypher/cypher_exec_mutate.c"
tam, mut = strip(T), strip(M)
callers = {}
for path in glob.glob("src/**/*.c", recursive=True):
    txt = strip(path)
    for fn in ("graph_store_node_version_stage(", "pdb_tam_node_versions_write("):
        for m in re.finditer(re.escape(fn), txt):
            line = txt[:m.start()].rsplit("\n", 1)[-1]
            if re.match(r"^(void|extern|static)\b", line) or re.match(r"^\w+\s*$", line) or line == "":
                continue            # a definition or a declaration
            callers.setdefault(fn, set()).add(path)
if callers.get("graph_store_node_version_stage(", set()) != {T}:
    bad.append("graph_store_node_version_stage must be called only from " + T)
wb = body_in(tam, "pdb_tam_node_versions_write")
if wb is None:
    bad.append(f"{T}: pdb_tam_node_versions_write is gone")
else:
    a, st = wb.find("pdb_graph_constraints_node_prop_constrained("), wb.find("graph_store_node_version_stage(")
    if a < 0 or st < 0 or a > st:
        bad.append(f"{T}: pdb_tam_node_versions_write must refuse a constrained key before staging")
pb = body_in(tam, "pdb_tam_node_versions_prepare")
if pb is None:
    bad.append(f"{T}: pdb_tam_node_versions_prepare is gone")
else:
    order = [pb.find(x) for x in ("pdb_tam_node_lock(", "graph_store_view_node_changed_since(",
                                  "pdb_tam_node_version_read(")]
    if min(order) < 0 or order != sorted(order):
        bad.append(f"{T}: pdb_tam_node_versions_prepare must lock, recheck, then read each node, "
                   "in that order")
rb = body_in(tam, "pdb_tam_node_version_read")
if rb is None:
    bad.append(f"{T}: pdb_tam_node_version_read is gone")
else:
    order = [rb.find(x) for x in ("graph_store_node_record(", "graph_store_node_props_jsonb(")]
    if min(order) < 0 or order != sorted(order):
        bad.append(f"{T}: pdb_tam_node_version_read must ask held-as-record before it reads "
                   "the container")
if callers.get("pdb_tam_node_versions_write(", set()) != {M}:
    bad.append("pdb_tam_node_versions_write must be called only from " + M)
sb = body_in(mut, "set_rows_versions")
if sb is None:
    bad.append(f"{M}: set_rows_versions is gone")
else:
    order = [sb.find(x) for x in ("table_open(relid, RowExclusiveLock)", "pdb_tam_node_versions_gate(",
                                  "pdb_tam_node_versions_prepare(", "pdb_tam_node_versions_write(")]
    if min(order) < 0 or order != sorted(order):
        bad.append(f"{M}: set_rows_versions must lock the table, ask the gate, prepare, then write")
    if mut.count("pdb_tam_node_versions_write(") != 1:
        bad.append(f"{M}: pdb_tam_node_versions_write is called only from set_rows_versions")
    o = [sb.find(x) for x in ("pdb_tam_node_versions_prepare(", "set_versions_match(",
                              "pdb_tam_node_versions_write(")]
    if min(o) < 0 or o != sorted(o):
        bad.append(f"{M}: set_rows_versions must prove each node its key named "
                   "(set_versions_match) after the prepare and before the write")
ob = body_in(mut, "merge_batch_operator")
if ob is None:
    bad.append(f"{M}: merge_batch_operator is gone")
else:
    o = [ob.find(x) for x in ("cypher_merge_lock_all(", "pdb_graph_constraints_key_nodes_each(",
                              "set_rows_versions(")]
    if min(o) < 0 or o != sorted(o) or ob.count("set_rows_versions(") != 1:
        bad.append(f"{M}: merge_batch_operator must lock the patterns, look up the keys, "
                   "then write once through set_rows_versions")
    for w in ("SPI_execute", "create_node_batch_insert(", "create_node_insert_row(",
              "pdb_tam_node_versions_write(", "graph_store_node_version_stage("):
        if w in ob:
            bad.append(f"{M}: merge_batch_operator writes only through set_rows_versions ({w})")

if bad:
    print("check-node-props-primitive: a node's property write can be read past:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-node-props-primitive: ok")
PY
