#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-detach-hidden.sh -- a Cypher DETACH DELETE refuses a relationship
# row security hides with the documented refusal, and only that.
#
# THE CLASS
#
# A DETACH DELETE runs as the caller, so the relationship policies hide the
# very relationships a check written in SQL looks for.  For a role row
# security confines, a node joined to a hidden relationship either reached
# the store's foreign-key error, which names the node and the table, or,
# when another graph held the node's row, left the hidden relationship in
# the statement's graph with an end that is no member, unreadable to every
# role.  The fix asks the store, which reads without row security, and
# must reveal no more than the documented refusal (SQLSTATE 42501, no
# node, no relationship).
#
# THE RULE (src/query/cypher/cypher_exec_mutate.c, src/engine/tam/graph_tam.c)
#
#  1. Every statement of the Cypher node delete that may remove the node's
#     row (the single-graph DELETE FROM pdb_nodes and the
#     pdb_scope_gc_node collection) runs through detach_node_removal, which
#     opens the store's window for the node when row security confines the
#     caller; neither is run by SPI_execute directly.
#  2. detach_node_removal opens the window with pdb_detach_hidden_push and
#     closes it with pdb_detach_hidden_pop inside PG_FINALLY, so an error
#     inside it does not leave the window open.
#  3. pdb_detach_hidden_pop restores the window it was given, rather than
#     clearing it: a nested Cypher delete in a trigger inside the window
#     must not end the enclosing one.  Both a transaction and a
#     subtransaction callback reset it.
#  4. The store converts its refusal only when the window names the node
#     being deleted (detach_hidden_node == nid).
#  5. The membership check (detach_refuse_hidden_member) asks the store
#     only after pg_class_aclcheck has found DELETE on pdb_nodes, and the
#     node delete calls it before the collection, under the same
#     condition that opens the window.
#
# The rule reads the text; plexaridb_tenant_isolation holds each case and
# catches what the text cannot.  Pass a repository root to check another
# tree.  Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

MUTATE = "src/query/cypher/cypher_exec_mutate.c"
TAM = "src/engine/tam/graph_tam.c"


def strip(t):
    t = re.sub(r"/\*.*?\*/", " ", t, flags=re.S)
    return re.sub(r"//[^\n]*", " ", t)


def func(text, name):
    """The body of the C function named name, by brace matching."""
    m = re.search(r"\n[A-Za-z_][\w \*]*\n?" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", text)
    if not m:
        return None
    i = m.end() - 1
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i:j + 1]
    return None


mutate = strip(open(MUTATE, encoding="utf-8").read())
tam = strip(open(TAM, encoding="utf-8").read())
bad = []

# 1. Each node-row removal runs through detach_node_removal.
for literal in ('"DELETE FROM pdb_nodes WHERE node_id = $1 AND in_default"',
                '"SELECT pdb_scope_gc_node($1)"'):
    hits = [m.start() for m in re.finditer(re.escape(literal), mutate)]
    if not hits:
        bad.append(f"{MUTATE}: the node delete's statement {literal} is gone; "
                   "update check-detach-hidden.sh with where it moved")
    for at in hits:
        rest = mutate[at:]
        call = re.search(r"\b(SPI_execute\w*|detach_node_removal)\s*\(", rest)
        if call is None or call.group(1) != "detach_node_removal":
            bad.append(f"{MUTATE}: {literal} runs without detach_node_removal "
                       "(the store's window for a confined DETACH DELETE)")

# 2. The window is opened and closed in PG_FINALLY.
body = func(mutate, "detach_node_removal")
if body is None:
    bad.append(f"{MUTATE}: detach_node_removal is missing")
else:
    fin = re.search(r"PG_FINALLY\s*\(\s*\)\s*;?\s*\{(.*?)\}\s*PG_END_TRY", body, re.S)
    if "pdb_detach_hidden_push(" not in body:
        bad.append(f"{MUTATE}: detach_node_removal does not open the window (pdb_detach_hidden_push)")
    if fin is None or "pdb_detach_hidden_pop(" not in fin.group(1):
        bad.append(f"{MUTATE}: detach_node_removal does not close the window in PG_FINALLY")
    if body.count("pdb_detach_hidden_pop(") != 1:
        bad.append(f"{MUTATE}: detach_node_removal closes the window outside PG_FINALLY too")

# 3. The pop restores; both callbacks reset.
pop = func(tam, "pdb_detach_hidden_pop")
if pop is None or not re.search(r"detach_hidden_node\s*=\s*save\.node_id\s*;", pop) \
        or not re.search(r"detach_hidden_level\s*=\s*save\.level\s*;", pop):
    bad.append(f"{TAM}: pdb_detach_hidden_pop does not restore the window it was given")
push = func(tam, "pdb_detach_hidden_push")
if push is None or "RegisterXactCallback(detach_hidden_xact" not in push \
        or "RegisterSubXactCallback(detach_hidden_subxact" not in push:
    bad.append(f"{TAM}: pdb_detach_hidden_push does not register both the transaction "
               "and the subtransaction callback")

# 4. The conversion names the node.
delete = func(tam, "pdb_tam_tuple_delete")
if delete is None:
    bad.append(f"{TAM}: pdb_tam_tuple_delete is missing")
else:
    calls = list(re.finditer(r"pdb_detach_hidden_refuse\s*\(", delete))
    if not calls:
        bad.append(f"{TAM}: pdb_tam_tuple_delete no longer converts the store's refusal")
    for c in calls:
        guard = delete[max(0, c.start() - 200):c.start()]
        if not re.search(r"if\s*\(\s*detach_hidden_node\s*==\s*nid\s*\)\s*$", guard.rstrip()):
            bad.append(f"{TAM}: pdb_tam_tuple_delete converts its refusal without "
                       "detach_hidden_node == nid")

# 5. The membership check: DELETE first, then the store; called before the
#    collection under the window's condition.
member = func(mutate, "detach_refuse_hidden_member")
if member is None:
    bad.append(f"{MUTATE}: detach_refuse_hidden_member is missing")
else:
    acl = re.search(r'pg_class_aclcheck\s*\(\s*pdb_relid\("pdb_nodes"\)\s*,\s*GetUserId\(\)\s*,'
                    r'\s*ACL_DELETE\s*\)\s*!=\s*ACLCHECK_OK\s*\)\s*return\s*;', member)
    ask = member.find("graph_store_node_has_edges_in_graph(")
    if acl is None or ask < 0 or acl.start() > ask:
        bad.append(f"{MUTATE}: detach_refuse_hidden_member asks the store before it "
                   "finds DELETE on pdb_nodes")
gc = mutate.find('"SELECT pdb_scope_gc_node($1)"')
if gc >= 0:
    before = mutate[max(0, gc - 1500):gc]
    if not re.search(r"bool\s+confined\s*=\s*del->detach\s*&&\s*pdb_row_security_confines\(\)\s*;", before) \
            or not re.search(r"if\s*\(\s*confined\s*\)\s*detach_refuse_hidden_member\s*\(", before):
        bad.append(f"{MUTATE}: the collection is not preceded by detach_refuse_hidden_member "
                   "under del->detach && pdb_row_security_confines()")
    after = mutate[gc:gc + 400]
    if not re.search(r"detach_node_removal\s*\(\s*sql\.data\s*,\s*entity_id\s*,\s*confined\s*\)", after):
        bad.append(f"{MUTATE}: the collection's window is not opened under the same condition "
                   "as the membership check")

for b in bad:
    print("check-detach-hidden: " + b)
if bad:
    sys.exit(1)
print("check-detach-hidden: OK")
PY
