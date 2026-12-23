#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-mapped-refresh-owner.sh -- a mapped graph's sources are read as
# the graph's owner, never as whoever happens to run the refresh.
#
# THE CLASS
#
# The janitor and the WAL apply worker connect as the bootstrap superuser.
# A refresh reads the graph's sources, so if they refreshed a graph as
# themselves, a view's function, a policy or a cast that the source's owner
# wrote would run as superuser: any role that could register a view, or put
# a row in the change log, would run code as superuser on the next
# automatic refresh.
#
# THE RULE
#
#   - The refresh bodies (_pdb_mapped_graph_refresh_body,
#     _pdb_mapped_graph_refresh_incremental_body) are called by no SQL; only
#     the owner switch's fixed statements in mapped_graph_owner.c name them,
#     and each body's first statement is _pdb_mapped_owner_guard(p_graph_name).
#   - The public refresh and sync functions are the switch:
#     _pdb_mapped_as_owner.
#   - The switch sets SECURITY_RESTRICTED_OPERATION; the guard and the way
#     back out (_pdb_mapped_as_caller) check InSecurityRestrictedOperation.
#   - The janitor and the WAL apply worker reach a refresh only through
#     pdb_mapped_refresh_isolated, and name no refresh function in SQL.
#   - Every registration claims the graph's owner (_pdb_mapped_claim_owner)
#     before its sync: the SQL registrations and the C ones.
#   - No pdb_graph_store_build() or ANALYZE of the graph's tables in a
#     function a refresh reaches, except through _pdb_mapped_as_caller.
#   - The change log carries its statement guard.
#
# The behaviour is the regress test plexaridb_mapped_graph's owner section
# and the TAP test that runs the janitor.

set -euo pipefail
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT" <<'PY'
import glob
import re
import sys

root = sys.argv[1]
errors = []

FUNC = re.compile(r'CREATE OR REPLACE FUNCTION\s+([\w.]+)\s*\(((?:(?!CREATE OR REPLACE FUNCTION)[^$])*?)'
                  r'AS\s+\$(\w*)\$(.*?)\$\3\$', re.S | re.I)
BODIES = ("_pdb_mapped_graph_refresh_body", "_pdb_mapped_graph_refresh_incremental_body")
MAPPED = ("sql/extension/012_mapped_graph.sql", "sql/extension/016_mapped_graph_incremental.sql")

def read(path):
    return open(f"{root}/{path}", encoding="utf-8").read()

def strip_sql_comments(text):
    return re.sub(r'--[^\n]*', '', text)

funcs = {}
for path in MAPPED:
    for m in FUNC.finditer(read(path)):
        funcs.setdefault(m.group(1).split(".")[-1], []).append((path, m.group(4)))

# 1. No SQL calls a refresh body; each body starts with the guard.
sql_files = sorted(glob.glob(f"{root}/sql/extension/*.sql") + glob.glob(f"{root}/sql/modules/*.sql"))
for full in sql_files:
    path = full[len(root) + 1:]
    if path.startswith("sql/extension/versions/"):
        continue
    text = strip_sql_comments(open(full, encoding="utf-8").read())
    for b in BODIES:
        for m in re.finditer(r'\b' + b + r'\s*\(', text):
            before = text[max(0, m.start() - 40):m.start()]
            if re.search(r'FUNCTION\s+$', before):
                continue
            errors.append(f"{path}: calls {b}; only the owner switch runs a refresh body")
for b in BODIES:
    if b not in funcs:
        errors.append(f"{b} not found")
        continue
    body = strip_sql_comments(funcs[b][0][1])
    first = re.search(r'\bBEGIN\b\s*(.*?;)', body, re.S)
    if not first or not re.fullmatch(r'PERFORM\s+_pdb_mapped_owner_guard\(\s*p_graph_name\s*\)\s*;',
                                     first.group(1).strip()):
        errors.append(f"{b}: its first statement is not PERFORM _pdb_mapped_owner_guard(p_graph_name)")

# 2. The public refresh and sync functions are the switch.
for name, action in (("pdb_mapped_graph_refresh", "refresh"),
                     ("pdb_mapped_graph_refresh_incremental", "refresh_incremental"),
                     ("pdb_mapped_graph_sync_nodes", "sync_nodes"),
                     ("pdb_mapped_graph_sync_edges", "sync_edges")):
    defs = funcs.get(name, [])
    if not any(f"_pdb_mapped_as_owner(p_graph_name, '{action}'" in body for _, body in defs):
        errors.append(f"{name} does not run through _pdb_mapped_as_owner(..., '{action}', ...)")

# 3. The switch, the guard and the way back.
owner_c = read("src/engine/storage/mapped_graph_owner.c")
def c_func(text, name):
    m = re.search(r'\n' + name + r'\s*\([^)]*\)\s*\{', text)
    if not m:
        return ""
    depth, i = 0, m.end() - 1
    for j in range(i, len(text)):
        if text[j] == '{':
            depth += 1
        elif text[j] == '}':
            depth -= 1
            if depth == 0:
                return text[i:j + 1]
    return ""
run = c_func(owner_c, "as_owner_run")
if "SECURITY_RESTRICTED_OPERATION" not in run or "SetUserIdAndSecContext(owner" not in run:
    errors.append("as_owner_run does not switch to the owner in a security-restricted operation")
if "resolve_owner(graph_id, check, true)" not in run:
    errors.append("as_owner_run does not check the caller has the owner's privileges")
# Only the sync after a Cypher write the access method has checked runs
# without the caller's check; every entry SQL can reach asks for it.
unchecked = [m.start() for m in re.finditer(r"as_owner_run\([^;]*,\s*false\);", owner_c)]
follow = c_func(owner_c, "pdb_mapped_follow_as_owner")
if len(unchecked) != 1 or len(re.findall(r"as_owner_run\([^;]*,\s*false\);", follow)) != 1:
    errors.append("as_owner_run is called without the caller's check outside pdb_mapped_follow_as_owner")
if "PG_FUNCTION_INFO_V1(pdb_mapped_follow_as_owner)" in owner_c:
    errors.append("pdb_mapped_follow_as_owner is callable from SQL")
for fn in ("_pdb_mapped_owner_guard", "_pdb_mapped_as_caller"):
    if "InSecurityRestrictedOperation()" not in c_func(owner_c, fn):
        errors.append(f"{fn} does not check that it runs in the owner's restricted operation")
if "gid != owner_switch.graph_id" not in c_func(owner_c, "_pdb_mapped_owner_guard"):
    errors.append("_pdb_mapped_owner_guard does not check the body is the switched graph's")
for action, stmt in (("refresh", "_pdb_mapped_graph_refresh_body"),
                     ("refresh_incremental", "_pdb_mapped_graph_refresh_incremental_body")):
    if stmt + "($1)" not in c_func(owner_c, "action_sql"):
        errors.append(f"action_sql does not run {stmt} for '{action}'")

# 4. The workers.
for path in ("src/engine/csr/csr_janitor.c", "src/engine/wal/pdb_wal_apply_worker.c"):
    text = read(path)
    if "pdb_mapped_refresh_isolated(" not in text:
        errors.append(f"{path} does not refresh through pdb_mapped_refresh_isolated")
    for m in re.finditer(r'"\s*SELECT\b[^"\n]*\b(pdb_mapped_graph_refresh\w*|pdb_mapped_refresh_pending|'
                         r'_pdb_mapped_graph_refresh\w*)\s*\(', text):
        errors.append(f"{path}: runs {m.group(1)} in SQL, as the worker's role; refresh "
                      "through pdb_mapped_refresh_isolated")
iso = c_func(owner_c, "pdb_mapped_refresh_isolated")
if 'as_owner_run(ids[i], names[i], "refresh_incremental"' not in iso:
    errors.append("pdb_mapped_refresh_isolated does not refresh each graph through the owner switch")
if "BeginInternalSubTransaction" not in iso:
    errors.append("pdb_mapped_refresh_isolated does not refresh each graph in its own subtransaction")

# 5. Registrations claim the owner.
for name in ("pdb_mapped_graph_create", "pdb_mapped_graph_create_topology",
             "pdb_mapped_graph_add_relation", "pdb_mapped_graph_add_join_table"):
    defs = [body for _, body in funcs.get(name, []) if "INSERT INTO pdb_mapped_graph_mappings" in body]
    if not defs:
        errors.append(f"{name}: no registering definition found")
    for body in defs:
        claim = body.find("_pdb_mapped_claim_owner(")
        sync = re.search(r'pdb_mapped_graph_sync_\w+\(|_pdb_mapped_as_owner\(', body)
        if claim < 0 or (sync and claim > sync.start()):
            errors.append(f"{name} does not claim the graph's owner before its sync")
reg_c = read("src/engine/storage/mapped_graph_register.c")
for fn in ("vgraph_create_internal", "vgraph_add_relation_internal"):
    body = c_func(reg_c, fn)
    if not body:
        errors.append(f"mapped_graph_register.c: {fn} not found")
    elif "claim_owner(graph_id)" not in body:
        errors.append(f"mapped_graph_register.c: {fn} does not claim the graph's owner")

# 6. No build or ANALYZE of the graph's tables in what a refresh reaches.
REACHED = ("_pdb_mapped_graph_refresh_body", "_pdb_mapped_graph_refresh_incremental_body",
           "_pdb_mapped_sync_nodes_body", "_pdb_mapped_sync_edges_body", "_pdb_mapped_sync_join",
           "_pdb_mapped_sync_nodes_keyed", "_pdb_mapped_sync_edges_keyed",
           "_pdb_mapped_sync_edges_of", "_pdb_mapped_build_if_behind", "_pdb_mapped_keyed_source")
for name in REACHED:
    for path, body in funcs.get(name, []):
        b = strip_sql_comments(body)
        if re.search(r'pdb_graph_store_build\s*\(|\bANALYZE\s+pdb_(?:edge|node)', b):
            errors.append(f"{path}: {name} builds or analyzes in the owner's switch; "
                          "use _pdb_mapped_as_caller")

# 7. The change log's guard.
if not re.search(r'CREATE TRIGGER _pdb_mapped_change_log_guard\s+BEFORE INSERT OR UPDATE OR DELETE '
                 r'OR TRUNCATE ON pdb_mapped_change_log\s+FOR EACH STATEMENT',
                 read("sql/extension/016_mapped_graph_incremental.sql")):
    errors.append("pdb_mapped_change_log has no statement guard on every write")

if errors:
    print("check-mapped-refresh-owner: FAIL")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print("check-mapped-refresh-owner: OK (refreshes read as the graph's owner)")
PY
