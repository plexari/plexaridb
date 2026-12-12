#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-acl-helpers.sh -- the SQL ACL helpers answer what the engine's scope
# shows, and take a NULL argument without reading it.
#
# THE CLASS
#
# pdb_acl_check, pdb_acl_validate_path and pdb_acl_accessible_nodes answer
# questions about what a session may see.  A helper that reads
# plexaridb.acl_node_predicate / acl_edge_predicate alone and pastes them
# into its SQL unchecked answers wrongly: under plexaridb.tenant_id it says
# true for another tenant's node, it checks a relationship without its
# endpoints, a missing id counts as "accessible", a predicate such as
# 'false) OR (true' widens the check, and a row limit per level silently
# truncates the answer.  pdb_acl_traversal_info must report has_acl true
# under a tenant.  A helper declared without STRICT that reads its text or
# jsonb argument as a pointer crashes the backend on a NULL, which restarts
# every session of the cluster.  The helpers are PUBLIC and reachable from
# a Cypher CALL.
#
# THE RULE
#
# In src/engine/storage/acl_traversal.c:
# 1. every SQL-callable entry reads argument n (PG_GETARG_*(n)) only after
#    it tests PG_ARGISNULL(n): a NULL answers NULL or no rows whatever the
#    declaration says;
# 2. every query over pdb_nodes / pdb_edges is composed in a function that
#    takes the session's scope from cypher_session_scope_clause (the
#    engine's builder: membership, tenant, labels, types, predicates, an
#    edge's endpoints); the file calls no membership-only builder
#    (pdb_scope_clause / pdb_scope_join) and reads no setting itself
#    (current_setting, GetConfigOption);
# 3. no query runs with a row limit but the one-row existence probe
#    (SPI tcount 0, or 1 in acl_probe): a limit would truncate an answer;
# 4. pdb_acl_traversal_info reads cypher_session_scope_info.
# In src/query/cypher/cypher_exec.c, cypher_session_scope_clause renders
# through cypher_scope_clause, the statement's full builder.
# In the SQL, the helpers are declared STRICT where they are declared
# (011_memory_projection.sql: one definition, check-module-shadowing.sh), with
# exactly the arguments listed below: none takes a predicate.
# test/tap/t/024_acl_helpers_null.pl calls them with NULLs in a cluster of
# its own; plexaridb_tenant_isolation checks each against MATCH.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

SRC = "src/engine/storage/acl_traversal.c"
EXEC = "src/query/cypher/cypher_exec.c"
DECLS = ("sql/extension/011_memory_projection.sql",)
# The helpers' SQL arguments, (name type), in order.  A new argument --
# a predicate above all -- fails until it is reviewed here.
ARGS = {
    "pdb_acl_check": ["entity_id bigint", "entity_type text"],
    "pdb_acl_validate_path": ["path_json jsonb"],
    "pdb_acl_accessible_nodes": ["source_id bigint", "max_depth int"],
    "pdb_acl_traversal_info": [],
}
STRICT = ("pdb_acl_check", "pdb_acl_validate_path", "pdb_acl_accessible_nodes")
bad = []


def strip_c(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


def functions(src):
    out = {}
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", src, re.M):
        i, depth = m.end(), 1
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        out[m.group(1)] = (m.start(), i, src[m.end():i])
    return out


src = strip_c(open(SRC).read())
funcs = functions(src)
line = lambda pos: src.count("\n", 0, pos) + 1

# 1. NULL arguments.
entries = re.findall(r"PG_FUNCTION_INFO_V1\(\s*(\w+)\s*\)", src)
for e in entries:
    if e not in funcs:
        bad.append(f"{SRC}: {e} not found")
        continue
    start, end, body = funcs[e]
    for g in re.finditer(r"\bPG_GETARG_\w+\s*\(\s*(\d+)\s*\)", body):
        n = g.group(1)
        test = re.search(r"\bPG_ARGISNULL\s*\(\s*" + n + r"\s*\)", body)
        if not test or test.start() > g.start():
            bad.append(f"{SRC}: {e} reads argument {n} before testing PG_ARGISNULL({n})")

# 2. Every row read through the session's scope.
for name, (start, end, body) in funcs.items():
    if re.search(r"\bFROM\s+pdb_(nodes|edges)\b", body) and \
            "cypher_session_scope_clause(" not in body:
        bad.append(f"{SRC}:{line(start)}: {name} reads pdb_nodes/pdb_edges without "
                   "cypher_session_scope_clause")
for pat, what in ((r"\bpdb_scope_(clause|join)\s*\(", "a membership-only builder"),
                  (r"\bcurrent_setting\b|\bGetConfigOption\w*\s*\(", "a setting read directly"),
                  (r"\bplexaridb_(tenant_id|allowed_\w+|acl_\w+|current_graph)\b",
                   "a scope variable read directly")):
    for m in re.finditer(pat, src):
        bad.append(f"{SRC}:{line(m.start())}: {what} ({m.group(0).rstrip('( ')}); the scope "
                   "comes from cypher_session_scope_clause")

# 3. No row limit but the existence probe.
for m in re.finditer(r"\bSPI_execute(?:_with_args|_plan)?\s*\(", src):
    i, depth = m.end(), 1
    while depth:
        depth += {"(": 1, ")": -1}.get(src[i], 0)
        i += 1
    last = src[m.end():i - 1].rsplit(",", 1)[-1].strip()
    who = next((n for n, (s, e, b) in funcs.items() if s <= m.start() < e), "file scope")
    if last == "0" or (last == "1" and who == "acl_probe"):
        continue
    bad.append(f"{SRC}:{line(m.start())}: {who} runs a query with row limit {last}; "
               "a limit would truncate the answer (0, or 1 for the existence probe)")

# 4. traversal_info reads the parsed scope.
if "cypher_session_scope_info(" not in funcs.get("pdb_acl_traversal_info", (0, 0, ""))[2]:
    bad.append(f"{SRC}: pdb_acl_traversal_info does not read cypher_session_scope_info")

# The builder side.
ex = strip_c(open(EXEC).read())
m = re.search(r"^cypher_session_scope_clause\s*\([^)]*\)\s*\{(.*?)^\}", ex, re.M | re.S)
if not m or not re.search(r"\bcypher_scope_clause\s*\(", m.group(1)):
    bad.append(f"{EXEC}: cypher_session_scope_clause does not render through "
               "cypher_scope_clause")

# The declarations.
for p in DECLS:
    t = open(p).read()
    for f, want in ARGS.items():
        decls = re.findall(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:plexaridb\.)?" + f +
                           r"\s*\((.*?)\)\s*RETURNS(.*?);", t, re.S | re.I)
        if not decls:
            bad.append(f"{p}: {f} is not declared here")
        for args, rest in decls:
            got = [re.sub(r"\s+DEFAULT\s+.*$", "", a.strip(), flags=re.I).lower()
                   for a in args.split(",") if a.strip()]
            got = [re.sub(r"\s+", " ", g).replace("integer", "int") for g in got]
            if got != want:
                bad.append(f"{p}: {f} is declared with ({', '.join(got)}), not "
                           f"({', '.join(want)}); none of these helpers takes a predicate")
            if f in STRICT and not re.search(r"\bSTRICT\b", rest, re.I):
                bad.append(f"{p}: {f} is declared without STRICT")

if bad:
    print("check-acl-helpers: an ACL helper answers outside the engine's scope or reads a NULL:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-acl-helpers: OK ({len(entries)} entries)")
PY
