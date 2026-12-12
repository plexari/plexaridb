#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-constraint-enforcement.sh -- declared constraints are checked in one
# place, on the tables every writer goes through.
#
# THE CLASS
#
# A check called by each Cypher write form itself, one call site per form,
# covers whatever subset that form remembers: a batched SET n.p, a SET
# n += map, REMOVE or an added label that skips the check, IS NOT NULL or a
# node's later labels left unchecked, and SQL writers that
# reach no call site at all.  A new write form that forgets the call is a
# silent bypass.
#
# Enforcement lives in src/engine/storage/graph_constraints.c: statement
# triggers on pdb_nodes, pdb_edges_topology and pdb_edge_payload check
# every new row, whoever wrote it.  The store's property primitives, which
# stage a version without writing a table, call its by-id checks.
#
# WHAT IT FLAGS
#
#   1. Any mention of validate_type_constraints under src/: a per-site
#      check, the shape this class forbids.
#   2. A store property primitive (pdb_node_props_write, pdb_node_props_delete,
#      pdb_edge_props_write, pdb_edge_props_delete) whose body does not call
#      pdb_graph_constraints_check_node_id / _check_edge_id.
#   3. A write to pdb_node_unique_keys outside graph_constraints.c: its keys
#      hold only while one file writes them.
#   4. pdb_graph_constraints_check_node_id not writing keys, or taking no
#      lock.  The store's primitives stage a version and fire no trigger, so
#      a check that only validates leaves a node's key behind its value,
#      which no later write catches; and without the lock CREATE CONSTRAINT
#      could build its keys past a staged version.
#   5. pdb_graph_constraints_nodes not writing keys on both of its paths,
#      the delete and the insert or update.
#   6. A table-AM insert outside the access method itself (table_multi_insert,
#      table_tuple_insert, simple_table_tuple_insert) in a file that does not
#      stand down for a node uniqueness constraint: it fires no trigger, so it
#      would write nodes with no key.  The node batch's direct write
#      (create_node_batch_direct) runs the statement's triggers around its
#      insert, the constraint's among them; check-node-batch-direct.sh holds
#      it to that, and it is the one function this rule leaves out.
#   7. The triggers whose state proves the keys whole (gc_key_trigger_names in
#      graph_constraints.c) differing from the triggers on pdb_nodes that keep
#      them in sql/extension/001_schema.sql, or the replica-mode marker not a
#      row trigger enabled for replica sessions: a key trigger left out of the
#      proof could be disabled with the keys still served.
#   8. pdb_graph_constraints_key_nodes reading the keys' table without the
#      per-snapshot permit first, or serving (from the table or the store's
#      node-keys section) under row security or for an external graph; or the
#      build of a constraint's keys (gc_build_keys, which clears and records
#      them, or checks the nodes of one whose keys live in the store) reached
#      from an entry point that does not lock writers out first.  (No
#      property version is staged over a node the delta holds as a record:
#      the primitives write that node's row instead, as
#      check-node-props-primitive.sh requires, so the keys never follow a
#      version the rows do not.)
#
# Exit 0 when clean, 1 with the offending lines otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os, re, sys

def uncomment(text):
    # comments blanked, newlines kept, so line numbers still hold
    def blank(m):
        return re.sub(r"[^\n]", " ", m.group(0))
    return re.sub(r"/\*.*?\*/|//[^\n]*", blank, text, flags=re.S)

bad = []
for dp, _, fs in os.walk("src"):
    for f in fs:
        if not f.endswith((".c", ".h")):
            continue
        p = os.path.join(dp, f)
        try:
            text = open(p, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        for n, line in enumerate(uncomment(text).split("\n"), 1):
            if "validate_type_constraints" in line:
                bad.append(f"{p}:{n}: validate_type_constraints (the per-site check) is back")

gs = open("src/engine/csr/graph_store.c", encoding="utf-8", errors="replace").read()
for fn, check in (("pdb_node_props_write", "pdb_graph_constraints_check_node_id"),
                  ("pdb_node_props_delete", "pdb_graph_constraints_check_node_id"),
                  ("pdb_edge_props_write", "pdb_graph_constraints_check_edge_id"),
                  ("pdb_edge_props_delete", "pdb_graph_constraints_check_edge_id")):
    m = re.search(r"\n%s\(PG_FUNCTION_ARGS\)\n\{(.*?)\n\}\n" % fn, gs, re.S)
    if m is None:
        bad.append(f"src/engine/csr/graph_store.c: {fn} not found")
    elif check not in m.group(1):
        bad.append(f"src/engine/csr/graph_store.c: {fn} stages a version without {check}")

gc_path = "src/engine/storage/graph_constraints.c"
gc = uncomment(open(gc_path, encoding="utf-8", errors="replace").read())

for dp, _, fs in os.walk("src"):
    for f in fs:
        p = os.path.join(dp, f)
        if f.endswith(".c") and p != gc_path:
            text = uncomment(open(p, encoding="utf-8", errors="replace").read())
            if re.search(r"(INSERT INTO|UPDATE|DELETE FROM)\s+\S*pdb_node_unique_keys", text):
                bad.append(f"{p}: writes pdb_node_unique_keys outside graph_constraints.c")

m = re.search(r"\npdb_graph_constraints_check_node_id\(int64 node_id, Jsonb \*props\)\n\{(.*?)\n\}\n", gc, re.S)
if m is None or "gc_keys_insert(" not in m.group(1) or "gc_keys_delete(" not in m.group(1):
    bad.append(f"{gc_path}: pdb_graph_constraints_check_node_id writes no keys: "
               "a stage fires no trigger, so a key would fall behind its value")
if m is None or "LockRelationOid" not in m.group(1):
    bad.append(f"{gc_path}: pdb_graph_constraints_check_node_id takes no lock: "
               "CREATE CONSTRAINT would build its keys past a stage")

m = re.search(r"\npdb_graph_constraints_nodes\(PG_FUNCTION_ARGS\)\n\{(.*?)\n\}\n", gc, re.S)
if m is None or m.group(1).count("gc_maintain_keys(trig)") != 2:
    bad.append(f"{gc_path}: pdb_graph_constraints_nodes keeps keys on only one of its paths")

for dp, _, fs in os.walk("src"):
    for f in fs:
        p = os.path.join(dp, f)
        if not f.endswith(".c") or p.startswith("src/engine/tam/"):
            continue
        text = uncomment(open(p, encoding="utf-8", errors="replace").read())
        if p == "src/query/cypher/cypher_exec_mutate.c":
            text = re.sub(r"\ncreate_node_batch_direct\([^)]*\)\n\{.*?\n\}\n", "\n", text,
                          count=1, flags=re.S)
        if re.search(r"\b(table_multi_insert|table_tuple_insert|simple_table_tuple_insert)\s*\(", text) \
           and "pdb_graph_constraints_any_keyed()" not in text:
            bad.append(f"{p}: a table-AM insert writes past the triggers with no stand-down "
                       "for a node uniqueness constraint (pdb_graph_constraints_any_keyed)")

# 8. The proof's triggers are the key triggers the schema creates on pdb_nodes.
schema = open("sql/extension/001_schema.sql", encoding="utf-8", errors="replace").read()
keeps = set()
for m in re.finditer(r"CREATE TRIGGER (\w+)\s+([^;]*?)EXECUTE FUNCTION (\w+)\(", schema):
    name, body, fn = m.group(1), m.group(2), m.group(3)
    if re.search(r"\bON pdb_nodes\b", body) and fn in (
            "_pdb_graph_constraints_nodes", "_pdb_node_unique_keys_truncate",
            "_pdb_graph_constraints_keys_unkept"):
        keeps.add(name)
        if fn == "_pdb_graph_constraints_keys_unkept":
            if "FOR EACH ROW" not in body:
                bad.append(f"sql/extension/001_schema.sql: {name} is not a row trigger "
                           "(logical replication's apply fires row triggers only)")
            if not re.search(r"ALTER TABLE pdb_nodes ENABLE REPLICA TRIGGER %s;" % name, schema):
                bad.append(f"sql/extension/001_schema.sql: {name} is not enabled for replica sessions")
m = re.search(r"gc_key_trigger_names\[\]\s*=\s*\{(.*?)\};", gc, re.S)
listed = set(re.findall(r'"(\w+)"', m.group(1))) if m else set()
if m is None:
    bad.append(f"{gc_path}: gc_key_trigger_names not found")
elif listed != keeps:
    bad.append(f"{gc_path}: gc_key_trigger_names {sorted(listed)} is not the key triggers "
               f"001_schema.sql creates on pdb_nodes {sorted(keeps)}")
elif list(re.findall(r'"(\w+)"', m.group(1))) != sorted(listed):
    bad.append(f"{gc_path}: gc_key_trigger_names is not in tgname order, as the proof lists them")

# 9. The lookup's gates and the build's lock.
m = re.search(r"\npdb_graph_constraints_key_nodes\(.*?\)\n\{(.*?)\n\}\n", gc, re.S)
body = m.group(1) if m else ""
# The table's read needs the permit before it; the store's answer
# (graph_store_key_resolve) holds every write, so it needs no permit, but
# both stand behind the row-security gate and the graph guard.
if m is None or "gc_probe_keys(" not in body or "gc_key_permitted(" not in body or \
   body.index("gc_key_permitted(") > body.index("gc_probe_keys(") or \
   "pdb_row_security_restricts()" not in body or "pdb_external_graph(" not in body or \
   ("graph_store_key_resolve(" in body and
    body.index("graph_store_key_resolve(") < body.index("pdb_row_security_restricts()")):
    bad.append(f"{gc_path}: pdb_graph_constraints_key_nodes serves keys without the "
               "snapshot's permit, the row-security gate or the graph guard")
m = re.search(r"\ngc_build_keys\(.*?\)\n\{(.*?)\n\}\n", gc, re.S)
if m is None or "gc_keys_record_whole(" not in m.group(1) or "DELETE FROM" not in m.group(1):
    bad.append(f"{gc_path}: gc_build_keys not found as the one build that clears and records "
               "a constraint's keys")
# Every function that reaches the build -- directly, or through
# gc_keys_home_set, which writes the home and builds -- takes the lock that
# keeps writers out before the call.  The build itself takes none.
LOCK = re.compile(r"LockRelationOid\([^;]*pdb_nodes[^;]*ShareRowExclusiveLock")
callers = 0
for fm in re.finditer(r"\n(\w+)\([^;{]*?\)\n\{(.*?)\n\}\n", gc, re.S):
    name, fbody = fm.group(1), fm.group(2)
    if name in ("gc_build_keys", "gc_keys_home_set"):
        continue
    calls = [c.start() for c in re.finditer(r"\b(gc_build_keys|gc_keys_home_set)\(", fbody)]
    if not calls:
        continue
    callers += 1
    lk = LOCK.search(fbody)
    if lk is None or lk.start() > min(calls):
        bad.append(f"{gc_path}: {name} builds a constraint's keys without locking writers "
                   "out before it reads the nodes")
if callers == 0:
    bad.append(f"{gc_path}: nothing calls gc_build_keys: the rule reads no entry point")

if bad:
    print("check-constraint-enforcement: constraints must be checked in graph_constraints.c alone:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-constraint-enforcement: every write is checked on the tables; the store's primitives check by id")
PY
