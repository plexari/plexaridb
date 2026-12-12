#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-merge-native-gate.sh -- a row read and locked by the query layer
# itself stays behind the gate that makes it the caller's own locking read.
#
# THE CLASS
#
# A statement run as the caller is checked by the executor: the caller's
# privileges on the table, row security, rules, the engine's scope text.  A
# node read by id from the access method and locked with table_tuple_lock
# is checked by nobody.  It answers what the statement answers only where
# every one of those would have added nothing, and a condition dropped from
# the gate is a read or a lock the caller was never granted, or a row a
# policy hides.
#
# THE RULE (src/query/)
#
# 1. table_tuple_lock and pdb_tam_fetch_node_row are called only from the
#    functions listed below.
# 2. merge_match_native asks merge_match_native_ok before it opens, reads or
#    locks anything, and returns false when the gate does.
# 3. merge_match_native_ok holds every arm: the switch, the unscoped default
#    graph, no restricted session, no tenant, no external graph, a writable
#    transaction outside parallel mode, scalar pattern values, the table the
#    name resolves to, SELECT and UPDATE checked apart (a two-bit mask
#    passes on either), and no row security in any form.
# 4. Under its lock merge_match_native requires the store's node table with
#    no rules and labels compared by bytes; checks the pattern on a row
#    before it locks it; and checks it again on the version a lock returned
#    after following an update.
#
# Exit 0 when clean, 1 with the findings otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

MUT = "src/query/cypher/cypher_exec_mutate.c"
# function -> why it may read or lock a row itself
ALLOWED = {
    ("src/query/cypher/cypher_exec_mutate.c", "merge_match_native"):
        "MERGE's match, behind merge_match_native_ok",
    ("src/query/cypher/cypher_exec_traverse.c", "native_fetch_direct"):
        "a read of properties, never a lock, behind native_fetch_direct_ok",
    ("src/query/cypher/cypher_visibility.c", "cypher_visibility_fetch_node"):
        "a read, never a lock, of a scan's node by id under the store filter, judged by the caller's own policies",
    ("src/query/cypher/cypher_visibility.c", "cypher_visibility_node"):
        "a read of the row to judge it by the caller's policies, never a lock; "
        "the object exists only where cypher_visibility_build admitted the caller",
}
LOCKERS = {("src/query/cypher/cypher_exec_mutate.c", "merge_match_native")}

def strip(text):
    """Comments and string contents blanked, offsets kept."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j])); i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i)); i = j
        elif text[i] == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            out.append(text[i:j + 1]); i = j + 1
        else:
            out.append(text[i]); i += 1
    return "".join(out)

def functions(text):
    """(name, start, end) of each function defined at column 0."""
    res = []
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", text, re.M):
        depth, i = 0, m.end() - 1
        while i < len(text):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        res.append((m.group(1), m.start(), i + 1))
    return res

def norm(s):
    return re.sub(r"\s+", " ", s)

bad = []
files = subprocess.run(["git", "ls-files", "src/query"], capture_output=True, text=True).stdout.split()
bodies = {}
for f in files:
    if not f.endswith((".c", ".h")):
        continue
    text = strip(open(f, encoding="utf-8", errors="replace").read())
    fns = functions(text)
    for name, a, b in fns:
        bodies[(f, name)] = text[a:b]
    for m in re.finditer(r"\b(table_tuple_lock|pdb_tam_fetch_node_row)\s*\(", text):
        owner = next((name for name, a, b in fns if a <= m.start() < b), None)
        line = text.count("\n", 0, m.start()) + 1
        if (f, owner) not in ALLOWED:
            bad.append(f"{f}:{line}: {owner or 'file scope'} calls {m.group(1)}: only "
                       f"{', '.join(sorted(n for _, n in ALLOWED))} may read or lock a row itself")
        elif m.group(1) == "table_tuple_lock" and (f, owner) not in LOCKERS:
            bad.append(f"{f}:{line}: {owner} takes a row lock: it is listed as a reader only")

gate = bodies.get((MUT, "merge_match_native_ok"))
match = bodies.get((MUT, "merge_match_native"))
if gate is None or match is None:
    bad.append(f"{MUT}: merge_match_native or merge_match_native_ok is gone: update this rule with what replaced it")
else:
    g = norm(gate)
    ARMS = [
        ("!plexaridb_merge_match_native ||", "the switch"),
        ("!pdb_ctx_default_graph(ctx) ||", "the unscoped default graph"),
        ("pdb_session_restricted() ||", "the restricted session"),
        ("pdb_tenant_active() ||", "the tenant"),
        ("pdb_external_graph(1) ||", "the external graph"),
        ("XactReadOnly ||", "the read-only transaction"),
        ("IsInParallelMode())", "parallel mode"),
        ("!(v.type == jbvString || v.type == jbvNumeric || v.type == jbvBool)", "the scalar pattern values"),
        ("!JsonContainerIsObject(&jb->root)", "the pattern as an object"),
        ("!OidIsValid(relid) ||", "the table found"),
        ('RelnameGetRelid("pdb_nodes") != relid ||', "the table the name resolves to"),
        ("pg_class_aclcheck(relid, user, ACL_SELECT) != ACLCHECK_OK ||", "SELECT on the table"),
        ("pg_class_aclcheck(relid, user, ACL_UPDATE) != ACLCHECK_OK ||", "UPDATE on the table"),
        ("check_enable_rls(relid, InvalidOid, true) != RLS_NONE)", "row security in any form"),
        ("Oid user = GetUserId();", "the current role"),
    ]
    for text, what in ARMS:
        if text not in g:
            bad.append(f"{MUT}: merge_match_native_ok does not refuse on {what} ({text})")
    if g.count("return true;") != 1 or not g.rstrip().endswith("return true; }"):
        bad.append(f"{MUT}: merge_match_native_ok returns true before its last statement")

    m = norm(match)
    first = m.find("if (!merge_match_native_ok(props, ctx, &relid)) return false;")
    if first < 0:
        bad.append(f"{MUT}: merge_match_native does not return false when merge_match_native_ok does")
    else:
        for call in ("table_open(", "relation_open(", "pdb_tam_fetch_node_row(", "table_tuple_lock(",
                     "graph_store_delta_view_open("):
            at = m.find(call)
            if 0 <= at < first:
                bad.append(f"{MUT}: merge_match_native reaches {call}...) before merge_match_native_ok")
    UNDER_LOCK = [
        ('rel->rd_rel->relam != get_am_oid("pdb_graph_am", true) ||', "the store's access method"),
        ("pdb_tam_relation_kind(rel) != PDB_TAM_KIND_NODE ||", "the node table"),
        ("rel->rd_rel->relhasrules ||", "a table without rules"),
        ("!get_collation_isdeterministic(lattr->attcollation)", "labels compared by bytes"),
    ]
    for text, what in UNDER_LOCK:
        if text not in m:
            bad.append(f"{MUT}: merge_match_native does not require {what} ({text})")
    chk = m.find("if (!merge_native_row_matches(slot,")
    lock = m.find("table_tuple_lock(")
    if chk < 0 or lock < 0 or chk > lock:
        bad.append(f"{MUT}: merge_match_native locks a row before the pattern is checked on it")
    trav = m.find("if (tmfd.traversed)")
    again = m.find("if (!merge_native_row_matches(lockslot,")
    if trav < 0 or again < trav:
        bad.append(f"{MUT}: merge_match_native does not check the pattern again on the version "
                   f"its lock followed an update to")
    if "LockTupleExclusive, LockWaitBlock, flags" not in m or \
       "if (!IsolationUsesXactSnapshot()) flags |= TUPLE_LOCK_FLAG_FIND_LAST_VERSION;" not in m:
        bad.append(f"{MUT}: merge_match_native does not lock as FOR UPDATE does (exclusive, waiting, "
                   f"the latest version only under READ COMMITTED)")

if bad:
    print("check-merge-native-gate: a row read or locked outside the caller's own locking read:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-merge-native-gate: OK ({len(ALLOWED)} functions read a row themselves, "
      f"{len(LOCKERS)} locks one, behind its gate)")
PY
