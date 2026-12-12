#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-relation-identity.sh -- the graph store is served to the
# extension's own tables only, and they are recognized by identity.
#
# THE CLASS
#
# A table access method that serves its one store to every table created
# on it, telling a table's kind by its column types, lets any role that
# can create a table (a TEMP one, on every version) read and write the
# whole graph through its own, around the extension's grants, row
# security and triggers.  Code that decides "node table" by columns (the
# key rewrite, the column hook, the index access method) lets a heap of
# the node table's columns read the store's nodes, and a drop hook that
# decides by name takes any table named pdb_edges_topology for the
# topology.  So a relation is the extension's when
# its OID is the one the extension's schema holds under that name
# (pdb_store_relid_identity), on the graph access method for a store read
# (pdb_store_relation_kind / pdb_store_relid_kind); no name, no columns.
#
# WHAT IT CHECKS
#
#   1. Every callback in pdb_graph_am_methods (graph_tam.c) that takes a
#      Relation asks the identity -- pdb_store_relation_require or
#      pdb_store_relation_kind -- or is listed below with the reason it
#      reaches no store row.  The index access method's build (through its
#      definition check), cost estimate and scan begin ask it; so do the key
#      rewrite (key_relid_is_node) and the column hook (col_rte_is_node).
#   2. The column-shape predicates (pdb_tam_rel_is_node,
#      pdb_tam_rel_is_payload) are called only by pdb_tam_check_shape, the
#      assertion on an own table's columns; pdb_tam_relation_kind answers
#      from pdb_store_relation_kind.
#   3. No C source under src/ compares a relation's name -- relname,
#      RelationGetRelationName, get_rel_name -- with a string, but
#      pdb_store_name_kind, the admission's one comparison (at CREATE the
#      new row is not yet visible to the syscache, so the OID cannot be
#      looked up), and the refusal's naming of a rewrite's source.  The
#      store's drop hook (gs_is_store_topology_relation, graph_store.c)
#      answers from pdb_store_relid_identity.
#   4. The object-access hook (graph_store.c) runs the admission on
#      OAT_POST_CREATE and the alter check on OAT_POST_ALTER; the admission
#      admits exactly the three names in the extension's schema, a rewrite's
#      transient table of one of them (so VACUUM FULL reaches its own
#      refusal), and a binary upgrade; relation_set_new_filelocator asks it
#      too; the reference
#      action and the endpoint check decide their table by identity, and
#      002_core_crud.sql revokes the endpoint check from PUBLIC.
#   5. SQL that looks one of the extension's relations up in the catalog by
#      name -- relname or tablename = / IN with a 'pdb_...' name, in a C
#      string literal (adjacent literals joined) or a SQL file -- also binds
#      its schema: 'plexaridb', plexaridb.<name>, the extension's namespace
#      (extnamespace), current_schema() in the install script, or a schema
#      variable (schemaname = v_...).  A same-named table elsewhere (a TEMP
#      one comes first in search_path) is not the extension's, and a
#      statistics read, an index report or an existence check must not
#      take it for one.
#
# The permanent tests are plexaridb_graph_tam_skeleton's (every route to a
# table on the access method refused; a table on it made by a catalog edit
# reads and writes nothing; a heap of the node table's columns reads its own
# rows) and test/tap/t/001_extension_lifecycle.pl's (the install refuses a
# schema another role created).
# Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import re, subprocess, sys

TAM = "src/engine/tam/graph_tam.c"
IDX = "src/engine/tam/graph_index_am.c"
KEYS = "src/engine/tam/tam_keys.c"
COLS = "src/engine/tam/tam_columns.c"
STORE = "src/engine/csr/graph_store.c"
CRUD = "sql/extension/002_core_crud.sql"

# Callbacks that take a Relation and reach no store row, with the reason.
EXEMPT = {
    "pdb_tam_slot_callbacks": "names the slot type",
    "pdb_tam_relation_set_new_filelocator": "asks the admission (rule 4) instead: a new relation has no identity yet",
    "pdb_tam_relation_needs_toast_table": "answers false",
    "pdb_tam_relation_vacuum": "a no-op: the store has no dead tuples",
    "pdb_tam_relation_copy_data": "refuses",
    "pdb_tam_relation_copy_for_cluster": "refuses",
    "pdb_tam_finish_bulk_insert": "a no-op",
    "pdb_tam_parallelscan_estimate": "sizes shared memory; the scan it serves asks at scan_begin",
    "pdb_tam_parallelscan_initialize": "initializes a cursor; the scan asks at scan_begin",
    "pdb_tam_parallelscan_reinitialize": "resets a cursor",
    "pdb_tam_tuple_satisfies_snapshot": "a slot a gated scan or fetch produced",
    "pdb_tam_tuple_insert_speculative": "refuses",
    "pdb_tam_tuple_complete_speculative": "refuses",
    "pdb_tam_index_delete_tuples": "refuses",
    "pdb_tam_tuple_fetch_row_version": "through pdb_tam_index_fetch_begin, which asks",
    "pdb_tam_index_validate_scan": "refuses",
    "pdb_tam_index_build_range_scan": "through pdb_tam_refuse_index_build, which asks",
}
GATE = re.compile(r"\bpdb_store_relation_(require|kind)\s*\(")
# Functions that may compare a relation's name: the admission's identity at
# CREATE, and a refusal that names a rewrite's transient table's source.
NAME_ALLOWED = {
    "pdb_store_name_kind": "the admission: at CREATE the new row is not yet visible to the syscache",
    "pdb_store_refuse_relation": "a message: a rewrite's transient table pg_temp_<oid> named after its source",
    "pdb_store_transient_of_own": "a rewrite's transient table pg_temp_<oid>: the source's identity is asked",
}
NAME_CMP = re.compile(
    r"\b(?:strcmp|strncmp|pg_strcasecmp|pg_strncasecmp)\s*\(\s*(?:"
    r"(?:NameStr\s*\(\s*[^()]*relname\s*\)|RelationGetRelationName\s*\([^()]*\)|get_rel_name\s*\([^()]*\)"
    r"|relname\b)\s*,\s*\"|\"[^\"]*\"\s*,\s*(?:NameStr\s*\(\s*[^()]*relname\s*\)"
    r"|RelationGetRelationName\s*\([^()]*\)|get_rel_name\s*\([^()]*\)|relname\b))")

bad = []

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def body(code, name):
    """The body of the function definition `name` (not a prototype)."""
    for m in re.finditer(r"^" + re.escape(name) + r"\s*\(", code, re.M):
        b = code.find("{", m.end())
        semi = code.find(";", m.end())
        if b < 0 or (0 <= semi < b):
            continue
        i, d = b + 1, 1
        while i < len(code) and d:
            d += {"{": 1, "}": -1}.get(code[i], 0)
            i += 1
        return code[b:i]
    return None

tam = strip(open(TAM).read())

# 1. the routine table's callbacks
m = re.search(r"pdb_graph_am_methods\s*=\s*\{(.*?)\};", tam, re.S)
if not m:
    bad.append(f"{TAM}: pdb_graph_am_methods not found")
    callbacks = []
else:
    callbacks = sorted(set(re.findall(r"=\s*(pdb_tam_\w+)", m.group(1))))
for cb in callbacks:
    b = body(tam, cb)
    if b is None:
        bad.append(f"{TAM}: callback {cb} not found")
        continue
    sig = re.search(r"^" + cb + r"\s*\(([^)]*)\)", tam, re.M | re.S)
    takes_rel = sig is not None and "Relation " in sig.group(1)
    if not takes_rel or cb in EXEMPT:
        continue
    if not GATE.search(b):
        bad.append(f"{TAM}: {cb} takes a Relation and asks no identity "
                   "(pdb_store_relation_require / pdb_store_relation_kind)")
for cb in EXEMPT:
    if cb not in callbacks:
        bad.append(f"{TAM}: {cb} is exempt but is not a callback (stale entry)")
for cb, via in (("pdb_tam_tuple_fetch_row_version", "pdb_tam_index_fetch_begin"),
                ("pdb_tam_index_build_range_scan", "pdb_tam_refuse_index_build")):
    b = body(tam, cb)
    vb = body(tam, via)
    if b is None or via not in b or vb is None or not GATE.search(vb):
        bad.append(f"{TAM}: {cb} is exempt as reached through {via}, which must ask the identity")

idx = strip(open(IDX).read())
for fn in ("pdb_idx_check_definition", "pdb_idx_costestimate", "pdb_idx_beginscan"):
    b = body(idx, fn)
    if b is None or not re.search(r"\b(pdb_idx_table_kind|pdb_store_relation_kind)\s*\(", b):
        bad.append(f"{IDX}: {fn} asks no identity")
b = body(idx, "pdb_idx_table_kind")
if b is None or "pdb_store_relid_identity" not in b:
    bad.append(f"{IDX}: pdb_idx_table_kind does not answer from pdb_store_relid_identity")
for path, fn in ((KEYS, "key_relid_is_node"), (COLS, "col_rte_is_node")):
    b = body(strip(open(path).read()), fn)
    if b is None or "pdb_store_relid_kind" not in b:
        bad.append(f"{path}: {fn} does not ask pdb_store_relid_kind")

# 2. the shape predicates
files = subprocess.check_output(["git", "ls-files", "src/*.c"], text=True).split()
for path in files:
    code = strip(open(path, encoding="utf-8", errors="replace").read())
    for fn in ("pdb_tam_rel_is_node", "pdb_tam_rel_is_payload"):
        for mm in re.finditer(r"\b" + fn + r"\s*\(", code):
            line_start = code.rfind("\n", 0, mm.start()) + 1
            if code[line_start:mm.start()].strip() == "" and path == TAM:
                continue                 # its definition
            # the enclosing function
            enc = None
            for fm in re.finditer(r"^([a-z_][a-z0-9_]*)\s*\(", code[:mm.start()], re.M):
                enc = fm.group(1)
            if path != TAM or enc != "pdb_tam_check_shape":
                ln = code.count("\n", 0, mm.start()) + 1
                bad.append(f"{path}:{ln}: {fn} decides a relation's kind by its columns; "
                           "ask pdb_store_relation_kind")
b = body(tam, "pdb_tam_relation_kind")
if b is None or "pdb_store_relation_kind" not in b:
    bad.append(f"{TAM}: pdb_tam_relation_kind does not answer from pdb_store_relation_kind")

# 3. names
for path in files:
    code = strip(open(path, encoding="utf-8", errors="replace").read())
    for mm in NAME_CMP.finditer(code):
        enc = None
        for fm in re.finditer(r"^([a-z_][a-z0-9_]*)\s*\(", code[:mm.start()], re.M):
            enc = fm.group(1)
        if path == TAM and enc in NAME_ALLOWED:
            continue
        ln = code.count("\n", 0, mm.start()) + 1
        bad.append(f"{path}:{ln}: a relation is told by its name -- compare its OID "
                   "with the extension's (pdb_store_relid_identity)")

# 4. the admission, the hooks, the triggers
store = strip(open(STORE).read())
if not re.search(r"OAT_POST_CREATE[^;{]*subId\s*==\s*0\)\s*\n\s*pdb_tam_admit_created_relation\(", store):
    bad.append(f"{STORE}: the object-access hook does not run pdb_tam_admit_created_relation "
               "on OAT_POST_CREATE of a relation")
if not re.search(r"OAT_POST_ALTER[^;{]*subId\s*==\s*0\)\s*\n\s*pdb_tam_check_altered_relation\(", store):
    bad.append(f"{STORE}: the object-access hook does not run pdb_tam_check_altered_relation "
               "on OAT_POST_ALTER of a relation")
b = body(tam, "pdb_store_name_is_own")
if b is None or "IsBinaryUpgrade" not in b or "pdb_extension_namespace" not in b \
        or "pdb_store_name_kind" not in b:
    bad.append(f"{TAM}: pdb_store_name_is_own must admit exactly the three names in the "
               "extension's schema, and a binary upgrade")
for fn in ("pdb_tam_admit_created_relation", "pdb_tam_relation_set_new_filelocator"):
    b = body(tam, fn)
    if b is None or "pdb_store_admits_new" not in b:
        bad.append(f"{TAM}: {fn} does not ask the admission (pdb_store_admits_new)")
b = body(tam, "pdb_store_admits_new")
if b is None or "pdb_store_name_is_own" not in b or "pdb_store_transient_of_own" not in b:
    bad.append(f"{TAM}: pdb_store_admits_new must admit the three names in the extension's "
               "schema and a rewrite's transient table of one of them, and nothing else")
b = body(tam, "pdb_store_transient_of_own")
if b is None or "pdb_store_relid_identity" not in b or "pdb_extension_namespace" not in b:
    bad.append(f"{TAM}: pdb_store_transient_of_own must ask the source's identity and the "
               "extension's schema")
for fn, kind in (("pdb_edge_endpoint_check", "PDB_TAM_KIND_TOPOLOGY"),
                 ("pdb_node_ref_action", "PDB_TAM_KIND_NODE")):
    b = body(tam, fn)
    if b is None or not re.search(r"pdb_store_relid_identity\s*\([^;]*\)\s*[!=]=\s*" + kind, b):
        bad.append(f"{TAM}: {fn} does not decide its table by identity ({kind})")
b = body(store, "gs_is_store_topology_relation")
if b is None or not re.search(r"pdb_store_relid_identity\s*\(\s*relid\s*\)\s*==\s*PDB_TAM_KIND_TOPOLOGY", b):
    bad.append(f"{STORE}: gs_is_store_topology_relation (the drop hook) does not answer from "
               "pdb_store_relid_identity")
crud = open(CRUD).read()
if not re.search(r"REVOKE\s+EXECUTE\s+ON\s+FUNCTION\s+pdb_edge_endpoint_check\(\)\s+FROM\s+PUBLIC", crud):
    bad.append(f"{CRUD}: pdb_edge_endpoint_check is not revoked from PUBLIC")

# 5. catalog lookups by name in SQL text
LOOKUP = re.compile(r"\b(relname|tablename)\s*(=|IN\s*\()\s*'pdb_", re.I)
BOUND = re.compile(r"'plexaridb'|plexaridb\.|extnamespace|current_schema\s*\(\)|schemaname\s*=\s*v_\w+", re.I)
sqlfiles = [f for f in subprocess.check_output(["git", "ls-files", "src/*.c", "sql/*.sql"], text=True).split()
            if "/versions/" not in f]
for f in sqlfiles:
    text = open(f, encoding="utf-8", errors="replace").read()
    if f.endswith(".c"):
        for mm in re.finditer(r'(?:"(?:[^"\\]|\\.)*"\s*)+', text):
            stmt = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', mm.group(0)))
            if LOOKUP.search(stmt) and not BOUND.search(stmt):
                ln = text.count("\n", 0, mm.start()) + 1
                bad.append(f"{f}:{ln}: a catalog lookup of an extension relation by name binds no schema")
    else:
        for lm in LOOKUP.finditer(text):
            a = text.rfind(";", 0, lm.start()) + 1
            e = text.find(";", lm.end())
            if not BOUND.search(text[a:e if e >= 0 else len(text)]):
                ln = text.count("\n", 0, lm.start()) + 1
                bad.append(f"{f}:{ln}: a catalog lookup of an extension relation by name binds no schema")

if bad:
    print("check-store-relation-identity: the graph store can be served to a relation "
          "that is not the extension's own:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-store-relation-identity: {len(callbacks)} access-method callbacks, the index "
      "access method, the key and column hooks and the triggers ask the identity; only the "
      "extension's own tables are admitted")
PY
