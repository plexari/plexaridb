#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-tenant-stamp.sh -- a node written under plexaridb.tenant_id is the
# tenant's on every write path, and nothing reaches the store around it.
#
# Under a tenant, one BEFORE ROW trigger on pdb_nodes stamps an untagged
# insert with the tenant, keeps the tenant's own tag, and refuses any other
# tag, and any update or delete of a row the tenant does not own.  It holds
# only while:
#   1. the trigger fires on INSERT, UPDATE and DELETE with no WHEN clause,
#      and its name sorts before every other BEFORE ROW trigger on pdb_nodes
#      (a trigger ahead of it would see the row unstamped);
#   2. the trigger function tests the tenant setting first, so an unscoped
#      write pays one comparison and nothing else;
#   3. the store refuses an untagged node or relationship payload in
#      tuple_insert and tuple_update (a disabled trigger, replica mode, a
#      later trigger stripping the tag), and multi_insert goes through
#      tuple_insert;
#   4. every C caller that inserts or updates rows directly (around the
#      executor, and so around the trigger's ordering guarantees) is listed
#      here and refuses under a tenant, or runs the table's triggers around
#      each row and, under a tenant, declines (leaves the write to an
#      ordinary SQL statement) (TRIGGERED;
#      check-node-batch-direct.sh holds its trigger sequence);
#   5. every Cypher CREATE or MERGE site inserts through
#      cypher_node_insert, whose RETURNING carries the stored
#      properties, and binds them (cypher_stored_node_props), so the row a
#      statement returns is the row it stored, stamp included;
#   6. the owner's bulk tools -- the store's property, delta and segment
#      writers, mapped registration and sync, the loaders' staging table
#      -- refuse to run under a tenant, and the mapped bulk copy refuses
#      under row security and checks the INSERT privilege;
#   7. a relationship is the tenant's by its endpoints: one statement-level
#      guard (edge_tenant_guard.c) on each command of pdb_edges_topology
#      and pdb_edge_payload, with its transition tables and no WHEN clause,
#      revoked from PUBLIC, testing the tenant first, checking its table's
#      identity and reading each endpoint from the store directly under
#      the node's SHARE lock.  A relationship's properties may carry no tag
#      (the payload backstop refuses only another tenant's);
#   8. user isolation's node trigger is the same guard for creator_id under
#      plexaridb.current_user_id: pdb_enable_user_isolation attaches
#      aa_pdb_node_user_guard on every operation with no WHEN clause, it
#      sorts after the tenant's trigger and before every other BEFORE ROW
#      trigger, nothing disables it, its entry point tests the user setting
#      first, neither entry point takes trigger arguments, the shared core
#      finds the properties column at its fixed position (no SPI), and the
#      owner's tools refuse under a user as under a tenant;
#   9. user isolation's relationship guards: aa_pdb_payload_user_guard on
#      pdb_edge_payload (every operation) and aa_pdb_edge_user_guard on
#      pdb_edges_topology (UPDATE and DELETE), no WHEN clause, each first
#      among its table's BEFORE ROW triggers, nothing disabling either; each
#      entry point tests the user first, takes no trigger arguments, checks
#      its table's identity, and the relationship guard reads the creator
#      from the store.
#  10. named-graph membership (membership_guard.c): one statement-level
#      guard on each command of pdb_node_graphs and pdb_edge_scope, with
#      its transition tables and no WHEN clause -- the tenant's entry point
#      attached with the tables, the user's by pdb_enable_user_isolation --
#      both revoked from PUBLIC and never disabled.  Each entry point tests
#      its setting first; the guard checks its table's identity, takes no
#      trigger arguments, runs no SPI, reads each node under its SHARE lock
#      (pdb_tam_node_owner_state) and each relationship's endpoints from
#      the store.  A removed row whose node or relationship is gone passes
#      only when this transaction's guards recorded the delete: the node
#      guard, the user's relationship guard and the tenant's relationship
#      delete entry (which runs the guard before it records) each record;
#  11. TRUNCATE and the graph catalog: a BEFORE TRUNCATE statement trigger
#      (pdb_scope_truncate_guard) on the store's tables, the membership
#      tables and the tables that hang off the nodes; a BEFORE statement trigger on every
#      command of pdb_graphs (pdb_graph_catalog_guard); pdb_create_graph and
#      pdb_drop_graph refuse at entry; and every SQL function that
#      TRUNCATEs a membership table, or writes membership or the store in
#      bulk (pdb_membership_migrate, pdb_scope_backfill,
#      pdb_graph_bulk_load), calls pdb_tenant_refuse_tool first, as the
#      store build (graph_store_build_pg) refuses at entry.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, subprocess, sys

root = sys.argv[1]
fail = []

def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
        return f.read()

def strip_c_comments(text):
    return re.sub(r"/\*.*?\*/|//[^\n]*", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)

def c_function(text, name):
    """The body of a C function defined as `name(` at column 0, or None
    (a forward declaration, which ends at `;`, is skipped)."""
    for m in re.finditer(r"^" + re.escape(name) + r"\(", text, flags=re.M):
        i = text.find("{", m.end())
        j = text.find(";", m.end())
        if i >= 0 and (j < 0 or i < j):
            break
    else:
        return None
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i:j + 1]
    return None

def files(prefixes, exts):
    out = subprocess.run(["git", "-C", root, "ls-files", "--"] + prefixes,
                         capture_output=True, text=True).stdout.split()
    if not out:   # a teeth copy without .git
        for p in prefixes:
            for d, _, fs in os.walk(os.path.join(root, p)):
                for f in fs:
                    out.append(os.path.relpath(os.path.join(d, f), root))
    return sorted(f for f in out if f.endswith(exts)
                  and "/versions/" not in f and "/generated/" not in f)

TRIGGER = "aa_pdb_node_tenant_guard"
schema = read("sql/extension/001_schema.sql")

# 1. the trigger's shape, and its place first among BEFORE ROW triggers
m = re.search(r"CREATE TRIGGER\s+" + TRIGGER + r"\b(.*?);", schema, flags=re.S)
want = ("BEFORE INSERT OR UPDATE OR DELETE ON pdb_nodes FOR EACH ROW "
        "EXECUTE FUNCTION pdb_node_tenant_guard()")
if not m:
    fail.append(f"sql/extension/001_schema.sql: no CREATE TRIGGER {TRIGGER}")
elif " ".join(m.group(1).split()) != want:
    fail.append(f"sql/extension/001_schema.sql: {TRIGGER} must be exactly "
                f"'{want}' (no WHEN clause, every operation); found "
                f"'{' '.join(m.group(1).split())}'")

before_row = set()
for rel in files(["sql", "src"], (".sql", ".c")):
    text = read(rel)
    for t in re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?(?:CONSTRAINT\s+)?TRIGGER\s+"
                         r"\"?(\w+)\"?(.*?)(?:;|'|\"\s*\)|$)", text, flags=re.S | re.I):
        body = " ".join(t.group(2).split())
        if (re.search(r"\bBEFORE\b", body, re.I)
                and re.search(r"\bON\s+(?:plexaridb\.)?pdb_nodes\b", body, re.I)
                and re.search(r"FOR\s+EACH\s+ROW", body, re.I)):
            before_row.add((t.group(1), rel))
for name, rel in sorted(before_row):
    if name != TRIGGER and name.encode() <= TRIGGER.encode():
        fail.append(f"{rel}: BEFORE ROW trigger {name} on pdb_nodes sorts before "
                    f"{TRIGGER}; it would see the row before the tenant's stamp")

for rel in files(["sql", "src"], (".sql", ".c")):
    if rel == "sql/extension/001_schema.sql":
        continue
    if TRIGGER in read(rel) and re.search(r"DISABLE\s+TRIGGER\s+" + TRIGGER, read(rel), re.I):
        fail.append(f"{rel}: disables {TRIGGER}")

# 2. the trigger function tests the tenant setting first
guard = strip_c_comments(read("src/engine/storage/tenant_guard.c"))
body = c_function(guard, "pdb_node_tenant_guard")
if body is None:
    fail.append("src/engine/storage/tenant_guard.c: no pdb_node_tenant_guard()")
else:
    stmts = [l.strip() for l in body[1:].splitlines() if l.strip()]
    decl = re.compile(r"^(?:const\s+)?[A-Za-z_]\w*(?:\s+\**|\s*\*+\s*)[A-Za-z_]\w*(?:\s*=\s*[^;]*)?;$")
    first = next((s for s in stmts if not decl.match(s)), "")
    if not re.match(r"if \(plexaridb_tenant_id == NULL \|\| plexaridb_tenant_id\[0\] == '\\0'\)$", first):
        fail.append("src/engine/storage/tenant_guard.c: pdb_node_tenant_guard's first "
                    f"statement must test plexaridb_tenant_id; it is '{first}'")

# 3. the store's backstop, in insert and update, and multi_insert through insert
tam = strip_c_comments(read("src/engine/tam/graph_tam.c"))
for fn in ("pdb_tam_tuple_insert", "pdb_tam_tuple_update"):
    b = c_function(tam, fn)
    if b is None:
        fail.append(f"src/engine/tam/graph_tam.c: no {fn}()")
        continue
    gate = re.search(r"if \(pdb_tenant_active\(\)\)\s*\{(.*?)\n\s*\}\n", b, flags=re.S)
    g = gate.group(1) if gate else ""
    # a node must carry the tenant's tag; a relationship's payload may carry
    # none, but never another tenant's
    for kind, check in (("PDB_TAM_KIND_NODE", "pdb_tenant_store_backstop"),
                        ("PDB_TAM_KIND_PAYLOAD", "pdb_tenant_payload_backstop")):
        if not re.search(kind + r"\)\s*" + check + r"\(", g):
            fail.append(f"src/engine/tam/graph_tam.c: {fn} must call {check} "
                        f"for {kind} rows under pdb_tenant_active()")
pb = c_function(guard, "pdb_tenant_payload_backstop") or ""
if not (re.search(r"tenant_value\(", pb) and re.search(r"!\s*tenant_value_is_session\(", pb)
        and "ereport(ERROR" in pb):
    fail.append("src/engine/storage/tenant_guard.c: pdb_tenant_payload_backstop must refuse a "
                "payload whose tenant_id is not the session's")
mi = c_function(tam, "pdb_tam_multi_insert")
if mi is None or "pdb_tam_tuple_insert(" not in mi:
    fail.append("src/engine/tam/graph_tam.c: pdb_tam_multi_insert must insert each row "
                "through pdb_tam_tuple_insert (the backstop)")

# 4. direct inserts and updates: every caller listed, and each refuses
direct = re.compile(r"\b(table_multi_insert|table_tuple_insert|simple_table_tuple_insert|"
                    r"heap_insert|heap_multi_insert|simple_heap_insert|table_tuple_update|"
                    r"simple_table_tuple_update|heap_update|simple_heap_update|"
                    r"CatalogTupleInsert|CatalogTupleInsertWithInfo|CatalogTuplesMultiInsertWithInfo|"
                    r"CatalogTupleUpdate|CatalogTupleUpdateWithInfo)\s*\(")
LISTED = {
    # mapped registration's bulk path: COPY-speed node and membership rows
    "bulk_register_via_multi_insert",
}
# Direct writers that run the table's triggers around each row, the tenant
# guard's among them, and leave a tenant's rows to the statement: each with
# its file and the gate that declines under a tenant
# (check-node-batch-direct.sh holds the trigger sequence).
TRIGGERED = {
    "create_node_batch_direct": ("src/query/cypher/cypher_exec_mutate.c",
                                 "create_node_batch_direct_relid"),
}
# Writers of a count table's rows, neither node nor relationship: a session
# with a tenant never takes the direct write (the statement's INSERT runs),
# and the table must be the plain heap an INSERT would serve no further.
# Each names its one table; a writer of an indexed table maintains indexes
# a plain index insert maintains whole (lc_simple_indexes), or declines.
COUNT_WRITERS = {
    "lc_edge_triple_deltas_put": ("src/engine/storage/label_counts.c",
                                  "pdb_triple_count_deltas", False),
    "lc_label_deltas_put": ("src/engine/storage/label_counts.c",
                            "pdb_label_count_deltas", True),
    "lc_node_writer_put": ("src/engine/storage/label_counts.c",
                           "pdb_store_node_writers", True),
}
for rel in files(["src"], (".c",)):
    if rel.startswith("src/include/"):
        continue
    text = strip_c_comments(read(rel))
    current = None
    for line in text.splitlines():
        fm = re.match(r"^([A-Za-z_]\w*)\(", line)
        if fm:
            current = fm.group(1)
        if direct.search(line):
            if current in COUNT_WRITERS and COUNT_WRITERS[current][0] == rel:
                continue
            if current in TRIGGERED and TRIGGERED[current][0] == rel:
                continue
            if current not in LISTED:
                fail.append(f"{rel}: {current or '?'} writes rows directly "
                            f"({direct.search(line).group(1)}); list it here and make it "
                            "refuse under a tenant (pdb_tenant_refuse_owner_tool)")
for fn, (rel, table, indexed) in COUNT_WRITERS.items():
    b = c_function(strip_c_comments(read(rel)), fn) or ""
    if not re.search(r"if \(!pdb_tenant_active\(\) && lc_delta_table_plain\(", b):
        fail.append(f"{rel}: {fn} must write directly only with no tenant set and onto "
                    "a plain table (!pdb_tenant_active() && lc_delta_table_plain(...))")
    if f'pdb_relid("{table}")' not in b or len(re.findall(r"pdb_relid\(", b)) != 1:
        fail.append(f"{rel}: {fn} must open {table} and nothing else")
    if indexed and not re.search(r"lc_delta_table_plain\([^;]*, true\)\)\s*\{\s*"
                                 r"CatalogIndexState ix = lc_simple_indexes\(rel\);\s*"
                                 r"if \(ix != NULL\)", b) or \
            (indexed and "CatalogOpenIndexes(" in b):
        fail.append(f"{rel}: {fn} must put rows only where lc_simple_indexes(rel) "
                    "opened the table's indexes")
    if not indexed and re.search(r"lc_delta_table_plain\([^;]*, true\)", b):
        fail.append(f"{rel}: {fn} admits indexes it does not maintain")
for fn, (rel, gate) in TRIGGERED.items():
    t = strip_c_comments(read(rel))
    if c_function(t, fn) is None:
        fail.append(f"{rel}: no {fn}() (renamed? update TRIGGERED)")
    g = c_function(t, gate) or ""
    if not re.search(r"if \(![A-Za-z_]+ \|\| pdb_tenant_active\(\)\)\s*return InvalidOid;", g):
        fail.append(f"{rel}: {gate} must decline under a tenant "
                    "(pdb_tenant_active() returns InvalidOid)")
reg = strip_c_comments(read("src/engine/storage/mapped_graph_register.c"))
for fn in LISTED:
    b = c_function(reg, fn) or ""
    if "pdb_tenant_refuse_owner_tool(" not in b:
        fail.append(f"src/engine/storage/mapped_graph_register.c: {fn} must refuse under a tenant")
b = c_function(reg, "bulk_register_via_multi_insert") or ""
if "check_enable_rls(" not in b or "ACL_INSERT" not in b:
    fail.append("src/engine/storage/mapped_graph_register.c: bulk_register_via_multi_insert "
                "must refuse under row security and check the INSERT privilege")

# 5. Cypher CREATE and MERGE insert through one builder and bind the stored row
mut_path = "src/query/cypher/cypher_exec_mutate.c"
mut = strip_c_comments(read(mut_path))
builder = c_function(mut, "cypher_node_insert") or ""
if not re.search(r"RETURNING node_id, properties", builder):
    fail.append(f"{mut_path}: cypher_node_insert's INSERT must return the stored "
                "properties (RETURNING node_id, properties)")
for rel in files(["src/query"], (".c",)):
    text = strip_c_comments(read(rel))
    for mm in re.finditer(r"INSERT INTO (?:plexaridb\.)?pdb_nodes\b", text):
        lineno = text.count("\n", 0, mm.start()) + 1
        if rel != mut_path or not builder or mm.start() < text.find(builder) \
                or mm.start() > text.find(builder) + len(builder):
            fail.append(f"{rel}:{lineno}: a node INSERT outside cypher_node_insert; "
                        "create nodes through it so the stored row is bound")
lines = mut.splitlines()
for i, line in enumerate(lines):
    # a call (indented), not the definition at column 0
    if re.search(r"^\s.*\bcypher_node_insert\(", line):
        window = "\n".join(lines[i:i + 20])
        if "cypher_stored_node_props()" not in window:
            fail.append(f"{mut_path}:{i + 1}: the node this INSERT stores is not bound "
                        "(cypher_stored_node_props) -- RETURN would show the map, not the row")

# 6. the owner's tools refuse under a tenant
OWNER_TOOLS = {
    "src/engine/csr/graph_store.c": [
        "pdb_node_props_write", "pdb_node_props_delete", "pdb_edge_props_write",
        "pdb_edge_props_delete", "graph_store_delta_add_pg", "graph_store_delta_remove_pg",
        "graph_store_segment_plant_pg"],
    "src/engine/storage/mapped_graph_register.c": [
        "vgraph_create_internal", "vgraph_add_relation_internal"],
}
for rel, fns in OWNER_TOOLS.items():
    text = strip_c_comments(read(rel))
    for fn in fns:
        b = c_function(text, fn)
        if b is None:
            fail.append(f"{rel}: no {fn}() (renamed? update this list)")
        elif "pdb_tenant_refuse_owner_tool(" not in b:
            fail.append(f"{rel}: {fn} must refuse under a tenant (pdb_tenant_refuse_owner_tool)")
mapped = read("sql/extension/012_mapped_graph.sql")
for fn in ("pdb_mapped_graph_sync_nodes", "pdb_mapped_graph_sync_edges"):
    overloads = re.findall(r"CREATE OR REPLACE FUNCTION " + fn + r"\(.*?\$\$(.*?)\$\$",
                           mapped, flags=re.S)
    if not overloads:
        fail.append(f"sql/extension/012_mapped_graph.sql: no {fn} (renamed? update this list)")
    for body in overloads:
        # each overload refuses first, or hands its arguments to one that does
        if not (re.search(r"BEGIN\s+(?:--[^\n]*\n\s*)*PERFORM pdb_tenant_refuse_tool\(", body)
                or re.search(r"RETURN " + fn + r"\(", body)):
            fail.append(f"sql/extension/012_mapped_graph.sql: an overload of {fn} must begin "
                        "with PERFORM pdb_tenant_refuse_tool(...) or delegate to one that does")
if not re.search(r"CREATE TRIGGER \w+ BEFORE INSERT OR UPDATE OR DELETE ON pdb_nodes_staging "
                 r"FOR EACH STATEMENT EXECUTE FUNCTION pdb_tenant_refuse_statement\(",
                 " ".join(schema.split())):
    fail.append("sql/extension/001_schema.sql: pdb_nodes_staging needs its statement trigger "
                "refusing under a tenant (pdb_tenant_refuse_statement)")

# 7. the relationship guard: under a tenant no write on either relationship
# table touches a relationship whose endpoints are not the tenant's
GUARD_TRIGGERS = {
    ("aa_pdb_edge_tenant_guard_ins", "INSERT", "pdb_edges_topology"): ("NEW",),
    ("aa_pdb_edge_tenant_guard_upd", "UPDATE", "pdb_edges_topology"): ("OLD", "NEW"),
    ("aa_pdb_edge_tenant_guard_del", "DELETE", "pdb_edges_topology"): ("OLD",),  # the delete entry
    ("aa_pdb_payload_tenant_guard_ins", "INSERT", "pdb_edge_payload"): ("NEW",),
    ("aa_pdb_payload_tenant_guard_upd", "UPDATE", "pdb_edge_payload"): ("NEW",),
    ("aa_pdb_payload_tenant_guard_del", "DELETE", "pdb_edge_payload"): ("OLD",),
}
crud = read("sql/extension/002_core_crud.sql")
crud_flat = " ".join(crud.split())
for (name, cmd, table), tables in GUARD_TRIGGERS.items():
    m = re.search(r"CREATE TRIGGER " + name + r" (.*?);", crud_flat)
    want = (f"AFTER {cmd} ON {table} REFERENCING "
            + " ".join(f"{t} TABLE AS guard_{t.lower()}" for t in tables)
            + " FOR EACH STATEMENT EXECUTE FUNCTION "
            + ("pdb_edge_tenant_delete_guard()" if name == "aa_pdb_edge_tenant_guard_del"
               else "pdb_edge_tenant_guard()"))
    if not m:
        fail.append(f"sql/extension/002_core_crud.sql: no CREATE TRIGGER {name}")
    elif m.group(1) != want:
        fail.append(f"sql/extension/002_core_crud.sql: {name} must be exactly '{want}' "
                    f"(statement-level, its transition tables, no WHEN); found '{m.group(1)}'")
if not re.search(r"REVOKE EXECUTE ON FUNCTION pdb_edge_tenant_guard\(\) FROM PUBLIC", crud):
    fail.append("sql/extension/002_core_crud.sql: pdb_edge_tenant_guard() must be revoked from PUBLIC")
eg_path = "src/engine/storage/edge_tenant_guard.c"
eg = strip_c_comments(read(eg_path))
egb = c_function(eg, "pdb_edge_tenant_guard")
if egb is None:
    fail.append(f"{eg_path}: no pdb_edge_tenant_guard()")
else:
    stmts = [l.strip() for l in egb[1:].splitlines() if l.strip()]
    decl = re.compile(r"^(?:const\s+)?[A-Za-z_]\w*(?:\s+\**|\s*\*+\s*)[A-Za-z_]\w*(?:\s*=\s*[^;]*)?;$")
    first = next((x for x in stmts if not decl.match(x)), "")
    if not re.match(r"if \(plexaridb_tenant_id == NULL \|\| plexaridb_tenant_id\[0\] == '\\0'\)$", first):
        fail.append(f"{eg_path}: pdb_edge_tenant_guard's first statement must test "
                    f"plexaridb_tenant_id; it is '{first}'")
    if "pdb_store_relid_identity(" not in egb:
        fail.append(f"{eg_path}: pdb_edge_tenant_guard must check its table's identity "
                    "(pdb_store_relid_identity)")
    if re.search(r"\btgn?args\b", egb):
        fail.append(f"{eg_path}: pdb_edge_tenant_guard takes no trigger arguments "
                    "(its table and command come from tg_relation and tg_event)")
if re.search(r"\bSPI_\w+\(", eg):
    fail.append(f"{eg_path}: the guard reads endpoints from the store directly, never through SPI")
if "pdb_tam_node_of_tenant(" not in eg:
    fail.append(f"{eg_path}: the guard must judge each endpoint by pdb_tam_node_of_tenant")
nt = c_function(tam, "pdb_tam_node_of_tenant") or ""
if not re.search(r"pdb_tam_node_lock\([^;]*RowShareLock", nt) or "SPI_" in nt:
    fail.append("src/engine/tam/graph_tam.c: pdb_tam_node_of_tenant must lock the node at "
                "SHARE (RowShareLock) and read it from the store directly")

# 8. user isolation's node trigger: the creator guard, the same shape
USER_TRIGGER = "aa_pdb_node_user_guard"
funcs_path = "sql/extension/010_sql_functions.sql"
funcs = read(funcs_path)
m = re.search(r"CREATE TRIGGER\s+" + USER_TRIGGER + r"\b(.*?);", funcs, flags=re.S)
want = ("BEFORE INSERT OR UPDATE OR DELETE ON pdb_nodes FOR EACH ROW "
        "EXECUTE FUNCTION pdb_node_creator_guard()")
if not m:
    fail.append(f"{funcs_path}: no CREATE TRIGGER {USER_TRIGGER}")
elif " ".join(m.group(1).split()) != want:
    fail.append(f"{funcs_path}: {USER_TRIGGER} must be exactly '{want}' (no WHEN clause, "
                f"every operation); found '{' '.join(m.group(1).split())}'")
if not USER_TRIGGER.encode() > TRIGGER.encode():
    fail.append(f"{USER_TRIGGER} must sort after {TRIGGER}: the tenant's stamp comes first")
for name, rel in sorted(before_row):
    if name not in (TRIGGER, USER_TRIGGER) and name.encode() <= USER_TRIGGER.encode():
        fail.append(f"{rel}: BEFORE ROW trigger {name} on pdb_nodes sorts before "
                    f"{USER_TRIGGER}; it would see the row before the user's stamp")
for rel in files(["sql", "src"], (".sql", ".c")):
    if re.search(r"DISABLE\s+TRIGGER\s+" + USER_TRIGGER + r"\b", read(rel), re.I):
        fail.append(f"{rel}: disables {USER_TRIGGER}")
body = c_function(guard, "pdb_node_creator_guard")
if body is None:
    fail.append("src/engine/storage/tenant_guard.c: no pdb_node_creator_guard()")
else:
    stmts = [l.strip() for l in body[1:].splitlines() if l.strip()]
    first = next((x for x in stmts if not decl.match(x)), "")
    if not re.match(r"if \(plexaridb_current_user_id == NULL \|\| "
                    r"plexaridb_current_user_id\[0\] == '\\0'\)$", first):
        fail.append("src/engine/storage/tenant_guard.c: pdb_node_creator_guard's first "
                    f"statement must test plexaridb_current_user_id; it is '{first}'")
for fn in ("pdb_node_tenant_guard", "pdb_node_creator_guard", "node_guard"):
    b = c_function(guard, fn) or ""
    if re.search(r"\btgn?args\b", b):
        fail.append(f"src/engine/storage/tenant_guard.c: {fn} takes no trigger arguments "
                    "(each entry point names its key)")
core = c_function(guard, "node_guard") or ""
if "guard_properties_attnum(" not in core:
    fail.append("src/engine/storage/tenant_guard.c: node_guard must find the properties column "
                "by its fixed position (guard_properties_attnum)")
if re.search(r"\bSPI_\w+\(", guard):
    fail.append("src/engine/storage/tenant_guard.c: the node guards read the row directly, "
                "never through SPI")
# 9. user isolation's relationship guards
EDGE_GUARDS = {
    "aa_pdb_payload_user_guard": ("pdb_edge_payload",
        "BEFORE INSERT OR UPDATE OR DELETE ON pdb_edge_payload FOR EACH ROW "
        "EXECUTE FUNCTION pdb_payload_creator_guard()"),
    "aa_pdb_edge_user_guard": ("pdb_edges_topology",
        "BEFORE UPDATE OR DELETE ON pdb_edges_topology FOR EACH ROW "
        "EXECUTE FUNCTION pdb_edge_creator_guard()"),
}
edge_before_row = set()
for rel in files(["sql", "src"], (".sql", ".c")):
    text = read(rel)
    for t in re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?(?:CONSTRAINT\s+)?TRIGGER\s+"
                         r"\"?(\w+)\"?(.*?)(?:;|'|\"\s*\)|$)", text, flags=re.S | re.I):
        tb = " ".join(t.group(2).split())
        tm = re.search(r"\bON\s+(?:plexaridb\.)?(pdb_edges_topology|pdb_edge_payload)\b", tb, re.I)
        if re.search(r"\bBEFORE\b", tb, re.I) and tm and re.search(r"FOR\s+EACH\s+ROW", tb, re.I):
            edge_before_row.add((t.group(1), tm.group(1), rel))
for name, (table, shape) in EDGE_GUARDS.items():
    m = re.search(r"CREATE TRIGGER\s+" + name + r"\b(.*?);", funcs, flags=re.S)
    if not m:
        fail.append(f"{funcs_path}: no CREATE TRIGGER {name}")
    elif " ".join(m.group(1).split()) != shape:
        fail.append(f"{funcs_path}: {name} must be exactly '{shape}'; found "
                    f"'{' '.join(m.group(1).split())}'")
    for other, otable, rel in sorted(edge_before_row):
        if otable == table and other != name and other.encode() <= name.encode():
            fail.append(f"{rel}: BEFORE ROW trigger {other} on {table} sorts before {name}; "
                        "it would see the row before the user's guard")
    for rel in files(["sql", "src"], (".sql", ".c")):
        if re.search(r"DISABLE\s+TRIGGER\s+" + name + r"\b", read(rel), re.I):
            fail.append(f"{rel}: disables {name}")
for fn, core_fn, kind in (("pdb_payload_creator_guard", "payload_guard", "PDB_TAM_KIND_PAYLOAD"),
                          ("pdb_edge_creator_guard", "edge_guard", "PDB_TAM_KIND_TOPOLOGY")):
    body = c_function(guard, fn)
    if body is None:
        fail.append(f"src/engine/storage/tenant_guard.c: no {fn}()")
        continue
    stmts = [l.strip() for l in body[1:].splitlines() if l.strip()]
    first = next((x for x in stmts if not decl.match(x)), "")
    if not re.match(r"if \(plexaridb_current_user_id == NULL \|\| "
                    r"plexaridb_current_user_id\[0\] == '\\0'\)$", first):
        fail.append(f"src/engine/storage/tenant_guard.c: {fn}'s first statement must test "
                    f"plexaridb_current_user_id; it is '{first}'")
    cb = c_function(guard, core_fn) or ""
    if re.search(r"\btgn?args\b", body + cb):
        fail.append(f"src/engine/storage/tenant_guard.c: {fn} takes no trigger arguments")
    if "guard_require_store_table(td->tg_relation, " + kind not in cb:
        fail.append(f"src/engine/storage/tenant_guard.c: {core_fn} must check its table's identity "
                    f"(guard_require_store_table ... {kind})")
if "pdb_tam_edge_props_by_id(" not in (c_function(guard, "edge_guard") or ""):
    fail.append("src/engine/storage/tenant_guard.c: edge_guard must read the relationship's creator "
                "from the store (pdb_tam_edge_props_by_id)")

rt = c_function(guard, "pdb_tenant_refuse_owner_tool") or ""
if not re.search(r"if \(pdb_user_active\(\)\)\s*ereport\(ERROR", rt):
    fail.append("src/engine/storage/tenant_guard.c: pdb_tenant_refuse_owner_tool must refuse "
                "under a user (pdb_user_active()) as under a tenant")

# 10. named-graph membership
MEMBER = {"pdb_node_graphs": "node_id", "pdb_edge_scope": "edge_id"}
CMDS = (("ins", "INSERT", ("NEW",)), ("upd", "UPDATE", ("OLD", "NEW")), ("del", "DELETE", ("OLD",)))
funcs_flat = " ".join(funcs.split())
for who, fn, text, path in (("tenant", "pdb_membership_tenant_guard", crud_flat,
                             "sql/extension/002_core_crud.sql"),
                            ("user", "pdb_membership_user_guard", funcs_flat, funcs_path)):
    for table in MEMBER:
        for suffix, cmd, tables in CMDS:
            name = f"aa_pdb_membership_{who}_guard_{suffix}"
            want = (f"AFTER {cmd} ON {table} REFERENCING "
                    + " ".join(f"{t} TABLE AS guard_{t.lower()}" for t in tables)
                    + f" FOR EACH STATEMENT EXECUTE FUNCTION {fn}()")
            if f"CREATE TRIGGER {name} {want};" not in text:
                fail.append(f"{path}: {name} on {table} must be exactly '{want}' "
                            "(statement-level, its transition tables, no WHEN)")
    if not re.search(r"REVOKE EXECUTE ON FUNCTION " + fn + r"\(\) FROM PUBLIC", crud):
        fail.append(f"sql/extension/002_core_crud.sql: {fn}() must be revoked from PUBLIC")
for rel in files(["sql", "src"], (".sql", ".c")):
    code = read(rel)
    code = strip_c_comments(code) if rel.endswith(".c") else re.sub(r"--[^\n]*", "", code)
    if re.search(r"DISABLE\s+TRIGGER\s+(aa_pdb_membership_\w+|aa_pdb_scope_truncate_guard|"
                 r"aa_pdb_graph_catalog_guard|ALL|USER)\b", code, re.I) and \
            re.search(r"pdb_node_graphs|pdb_edge_scope|pdb_graphs\b", code):
        fail.append(f"{rel}: disables a membership, truncate or catalog guard")
mg_path = "src/engine/storage/membership_guard.c"
mg = strip_c_comments(read(mg_path))
for fn, var in (("pdb_membership_tenant_guard", "plexaridb_tenant_id"),
                ("pdb_membership_user_guard", "plexaridb_current_user_id")):
    b = c_function(mg, fn)
    if b is None:
        fail.append(f"{mg_path}: no {fn}()")
        continue
    stmts = [l.strip() for l in b[1:].splitlines() if l.strip()]
    if not stmts or not re.match(r"if \(" + var + r" == NULL \|\| " + var + r"\[0\] == '\\0'\)$",
                                 stmts[0]):
        fail.append(f"{mg_path}: {fn}'s first statement must test {var}")
core = c_function(mg, "membership_guard") or ""
if "membership_relid_kind(" not in core:
    fail.append(f"{mg_path}: membership_guard must check its table's identity (membership_relid_kind)")
if re.search(r"\btgn?args\b", mg):
    fail.append(f"{mg_path}: the membership guard takes no trigger arguments")
if re.search(r"\bSPI_\w+\(", mg):
    fail.append(f"{mg_path}: the membership guard reads the store directly, never through SPI")
if "pdb_tam_node_owner_state(" not in (c_function(mg, "node_state") or ""):
    fail.append(f"{mg_path}: node_state must read the node through pdb_tam_node_owner_state")
if "pdb_tam_edge_endpoints(" not in (c_function(mg, "edge_state") or ""):
    fail.append(f"{mg_path}: edge_state must read the endpoints through pdb_tam_edge_endpoints")
jr = c_function(mg, "membership_judge_rows") or ""
if not re.search(r"state == PDB_NODE_MISSING && !is_new && deleted_under_guard\(", jr):
    fail.append(f"{mg_path}: a missing node or relationship passes only on a removed row this "
                "transaction's guard deleted (deleted_under_guard)")
if not re.search(r"if \(isnull\)\s*ereport\(ERROR", jr):
    fail.append(f"{mg_path}: a null id must be refused")
os_ = c_function(tam, "pdb_tam_node_owner_state") or ""
if not re.search(r"pdb_tam_node_lock\([^;]*RowShareLock", os_) or "SPI_" in os_:
    fail.append("src/engine/tam/graph_tam.c: pdb_tam_node_owner_state must lock the node at SHARE "
                "and read it from the store directly")
ng = c_function(guard, "node_guard") or ""
if "pdb_membership_note_deleted(PDB_MEMBER_NODE" not in ng:
    fail.append("src/engine/storage/tenant_guard.c: node_guard must record the nodes its delete "
                "lets go (pdb_membership_note_deleted)")
if "pdb_membership_note_deleted(PDB_MEMBER_EDGE" not in (c_function(guard, "edge_guard") or ""):
    fail.append("src/engine/storage/tenant_guard.c: edge_guard must record the relationships its "
                "delete lets go (pdb_membership_note_deleted)")
dg = c_function(mg, "pdb_edge_tenant_delete_guard") or ""
gi, ni = dg.find("pdb_edge_tenant_guard(fcinfo)"), dg.find("pdb_membership_note_deleted(")
if gi < 0 or ni < 0 or gi > ni:
    fail.append(f"{mg_path}: pdb_edge_tenant_delete_guard must run pdb_edge_tenant_guard before "
                "it records anything")

# 11. TRUNCATE, the graph catalog and the bulk tools
for table in ("pdb_nodes", "pdb_edges_topology", "pdb_edge_payload", "pdb_node_graphs",
              "pdb_edge_scope", "pdb_node_embeddings", "pdb_node_fulltext"):
    want = (f"CREATE TRIGGER aa_pdb_scope_truncate_guard BEFORE TRUNCATE ON {table} "
            "FOR EACH STATEMENT EXECUTE FUNCTION pdb_scope_truncate_guard();")
    if want not in crud_flat:
        fail.append(f"sql/extension/002_core_crud.sql: missing '{want}'")
    if f'"{table}"' not in (re.search(r"truncate_guarded\[\] = \{(.*?)\};", mg, re.S) or [None, ""])[1]:
        fail.append(f"{mg_path}: truncate_guarded must list {table}")
if ("CREATE TRIGGER aa_pdb_graph_catalog_guard BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON "
        "pdb_graphs FOR EACH STATEMENT EXECUTE FUNCTION pdb_graph_catalog_guard();") not in crud_flat:
    fail.append("sql/extension/002_core_crud.sql: pdb_graphs needs aa_pdb_graph_catalog_guard on "
                "every command, BEFORE, FOR EACH STATEMENT")
for fn in ("pdb_scope_truncate_guard", "pdb_graph_catalog_guard"):
    if not re.search(r"REVOKE EXECUTE ON FUNCTION " + fn + r"\(\) FROM PUBLIC", crud):
        fail.append(f"sql/extension/002_core_crud.sql: {fn}() must be revoked from PUBLIC")
pc = strip_c_comments(read("src/engine/storage/plexaridb.c"))
for fn in ("pdb_create_graph", "pdb_drop_graph"):
    b = c_function(pc, fn) or ""
    i, j = b.find("pdb_graph_catalog_refuse("), b.find("SPI_")
    if i < 0 or (j >= 0 and j < i):
        fail.append(f"src/engine/storage/plexaridb.c: {fn} must call pdb_graph_catalog_refuse "
                    "before anything else it runs")
gsb = c_function(strip_c_comments(read("src/engine/csr/graph_store.c")), "graph_store_build_pg") or ""
if "pdb_tenant_refuse_owner_tool(" not in gsb:
    fail.append("src/engine/csr/graph_store.c: graph_store_build_pg must refuse under a tenant or "
                "a user at entry")
TOOLS = {"pdb_membership_migrate", "pdb_scope_backfill", "pdb_graph_bulk_load"}
for rel in files(["sql/extension"], (".sql",)):
    text = read(rel)
    for fm in re.finditer(r"CREATE OR REPLACE FUNCTION (\w+)\((.*?)\$(\w*)\$(.*?)\$\3\$",
                          text, flags=re.S):
        name, body = fm.group(1), fm.group(4)
        code = re.sub(r"--[^\n]*", "", body)
        writes = re.search(r"\bTRUNCATE\b[^;]*\b(pdb_node_graphs|pdb_edge_scope)\b", code, re.I) or \
            (re.search(r"session_replication_role|DISABLE\s+TRIGGER", code, re.I) and
             re.search(r"pdb_node_graphs|pdb_edge_scope", code))
        if writes or name in TOOLS:
            first = re.search(r"\bBEGIN\b\s*(.*?);", code, re.S)
            if not first or not re.match(r"PERFORM pdb_tenant_refuse_tool\('" + name + r"'\)$",
                                         " ".join(first.group(1).split())):
                fail.append(f"{rel}: {name} writes membership around the guards or in bulk and must "
                            f"begin with PERFORM pdb_tenant_refuse_tool('{name}')")

if fail:
    print("check-tenant-stamp: a node or relationship write path escapes the tenant guard:")
    for f in fail:
        print("  " + f)
    sys.exit(1)
print("check-tenant-stamp: the tenant and user guards cover every node and relationship write path")
PY
