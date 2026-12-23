#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-mapped-source-oid.sh -- a mapped graph reads its source by OID,
# never by the name it was registered under.
#
# THE CLASS
#
# A mapping keeps the schema and table it was registered under as its
# identity.  After ALTER TABLE ... RENAME (or a renamed schema) that name is
# another table's, or none: a sync that builds its read from the name reads a
# table nobody registered, and its rows become the graph's, readable by every
# reader of the graph; a change logged under the table's new name reaches no
# mapping and is lost.
#
# THE RULE
#
#   - sql/extension/012_mapped_graph.sql, 016_mapped_graph_incremental.sql
#     and 030_graph_dump.sql: no function body formats a relation from names
#     (%I.%I), looks one up by relname, quotes a name with quote_ident or logs
#     TG_TABLE_NAME, unless it is listed in NAME_EXEMPT with its reason
#     (registration resolves the caller's text once, to store the OID).  A
#     sync reads the name _pdb_mapped_source_rel answers from the OID.
#   - src/engine/storage/graph_dump.c, the dump carrier: no function looks a
#     relation, schema or type up by name (get_relname_relid,
#     get_namespace_oid, TYPENAMENSP) unless NAME_EXEMPT lists it: the
#     restore resolves a registration's names once, in one function, to
#     store the OIDs.
#   - The change-log triggers run as the log's owner and ask
#     _pdb_vchange_source, which matches the table they fire on to the
#     mapping their arguments name, and log nothing when it answers false
#     (the graph they name does not exist).
#   - src/engine/storage/mapped_graph_register.c: each registration asks
#     register_oid before its first read of the source and source_held after
#     its last.
#   - The WAL apply worker matches a decoded change to its mapping by
#     source_oid, and the decoder emits the table's relid.
#
# Presence and order within a function, not each path through it.  The path
# rule is the regress test plexaridb_mapped_graph's rename section, which
# renames a registered source, puts another table under its old name and runs
# every refresh.

set -euo pipefail
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT" <<'PY'
import re
import sys

root = sys.argv[1]

NAME_EXEMPT = {
    "_pdb_split_qualified": "registration: splits the caller's text into schema and table",
    "_pdb_source_exists": "registration: the caller's text names a relation",
    "_pdb_column_exists": "registration: the caller's text names a column",
    "pdb_mapped_graph_auto_register": "registration: discovers the tables of the schemas named",
    "_pdb_topology_source": "registration: resolves the caller's text once, to store the OID",
    "_pdb_mapped_register_oid": "registration: resolves the caller's text once, to store the OID",
    "_pdb_vchange_key_expr": "formats a transition table's alias and a key column, not a relation",
    "_pdb_mapped_vector_props": "formats the row alias and a column, not a relation; reads the source by its OID",
    "gd_resolve_registration": "restore: resolves the names a dump carries once, to store the OIDs",
    "_pdb_dump_name": "spells a name for a message, escaped; never a relation to read",
    "pdb_mapped_graph_verify": "reports a source's current name, read from its OID, beside the registered one",
    "gd_rel_is_own": "the carrier's own table, by its fixed name in the extension's schema",
}
NAME_FORMS = [
    (r"%I\.%I", "formats a relation from names"),
    (r"\brelname\b", "looks a relation up by name"),
    (r"\bquote_ident\(", "quotes a name into a relation"),
    (r"\bTG_TABLE_NAME\b", "logs the table's current name"),
]
TRIGGERS = ("_pdb_vchange_stmt_insert_rows", "_pdb_vchange_stmt_delete_rows", "_pdb_vchange_stmt_update_rows")

errors = []
seen = set()
bodies = {}
for path in ("sql/extension/012_mapped_graph.sql",
             "sql/extension/016_mapped_graph_incremental.sql",
             "sql/extension/030_graph_dump.sql"):
    src = open(f"{root}/{path}", encoding="utf-8").read()
    for m in re.finditer(r'CREATE OR REPLACE FUNCTION (\w+)\(((?:(?!CREATE OR REPLACE FUNCTION).)*?)\$\$(.*?)\$\$',
                         src, re.S):
        name, head, body = m.group(1), m.group(2), m.group(3)
        bodies[name] = (path, head, body)
        line = src.count("\n", 0, m.start()) + 1
        for form, what in NAME_FORMS:
            if re.search(form, body):
                seen.add(name)
                if name not in NAME_EXEMPT:
                    errors.append(f"{path}:{line}: {name} {what}; a sync reads the name "
                                  "_pdb_mapped_source_rel answers from the mapping's OID")
C_LOOKUP = re.compile(r"\b(get_relname_relid|get_namespace_oid|TYPENAMENSP|RangeVarGetRelid)\b")


def c_functions_early(src):
    out = {}
    for m in re.finditer(r"^([A-Za-z_]\w*)\(.*?^\}", src, re.M | re.S):
        out[m.group(1)] = m.group(0)
    return out


dump_path = "src/engine/storage/graph_dump.c"
for name, body in c_functions_early(open(f"{root}/{dump_path}", encoding="utf-8").read()).items():
    hit = C_LOOKUP.search(body)
    if hit:
        seen.add(name)
        if name not in NAME_EXEMPT:
            errors.append(f"{dump_path}: {name} looks a name up ({hit.group(1)}); the restore "
                          "resolves a registration's names in gd_resolve_registration alone")
for name in NAME_EXEMPT:
    if name not in seen:
        errors.append(f"NAME_EXEMPT names {name}, which no longer resolves a name")

for name in TRIGGERS:
    if name not in bodies:
        errors.append(f"{name} not found")
        continue
    path, head, body = bodies[name]
    if "SECURITY DEFINER" not in head:
        errors.append(f"{path}: {name} does not write the log as its owner (SECURITY DEFINER), "
                      "so a role without the extension's schema cannot write a registered table")
    if "_pdb_vchange_source(" not in body:
        errors.append(f"{path}: {name} does not ask _pdb_vchange_source, so a trigger a role "
                      "puts on its own table can log changes for another graph")
    elif not re.search(r"IF NOT _pdb_vchange_source\([^;]*\) THEN\s+RETURN NULL;\s+END IF;", body):
        errors.append(f"{path}: {name} logs without heeding _pdb_vchange_source's answer, so a "
                      "trigger naming a graph that does not exist logs rows a graph later "
                      "made with that id would read")


def c_functions(src):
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
                out[m.group(1)] = "\n".join(lines[j:k + 1])
                i = k
        i += 1
    return out


reg_path = "src/engine/storage/mapped_graph_register.c"
reg = c_functions(open(f"{root}/{reg_path}", encoding="utf-8").read())
READS = re.compile(r'\b(get_sync_nodes_plan|get_tombstone_plan|get_sync_edges_plan|'
                   r'bulk_register_via_\w+)\(')
for fn in ("vgraph_create_internal", "vgraph_add_relation_internal"):
    body = reg.get(fn)
    if body is None:
        errors.append(f"{reg_path}: {fn} not found")
        continue
    reads = [m.start() for m in READS.finditer(body)]
    resolve = body.find("register_oid(")
    held = body.rfind("source_held(")
    if not reads:
        errors.append(f"{reg_path}: {fn} reads no source the rule knows of; update the rule")
        continue
    if resolve < 0 or resolve > reads[0]:
        errors.append(f"{reg_path}: {fn} reads its source before register_oid, so a name the "
                      "graph holds for a renamed table reads whatever holds it now")
    if held < reads[-1]:
        errors.append(f"{reg_path}: {fn} does not ask source_held after its last read")

worker = open(f"{root}/src/engine/wal/pdb_wal_apply_worker.c", encoding="utf-8").read()
if not re.search(r"m\.source_oid\s*=\s*c\.relid", worker):
    errors.append("src/engine/wal/pdb_wal_apply_worker.c: a decoded change is matched to its "
                  "mapping by name, not source_oid")
decoder = open(f"{root}/src/engine/wal/pdb_logical_decoder.c", encoding="utf-8").read()
if '\\"relid\\"' not in decoder:
    errors.append("src/engine/wal/pdb_logical_decoder.c: a change event carries no relid")

if errors:
    print("check-mapped-source-oid: a mapped graph may read its source by name:")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print("check-mapped-source-oid: OK -- every sync reads its source by OID, every change is "
      "logged for the mapping it fired on")
PY
