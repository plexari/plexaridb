#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-am-rls-lock.sh -- every way into the graph tables' rows passes the
# row-security record's lock.
#
# THE CLASS
#
# pg_dump carries pdb_rls_record, what pdb_enable_rls and user isolation
# set up, but not the policies themselves, so a restored database holds a
# record its catalog does not meet.  While it does, the graph is locked to
# every role but a superuser (pdb_rls_lock_holds, plexaridb.c).  A way into
# the rows that does not ask the lock serves a tenant the whole graph with
# no policy at all: a new access-method callback, or a store reader that
# judges the tenant's policies itself and would judge by the policies the
# restore left out.
#
# THE RULE
#
# 1. Every entry of the graph access method's TableAmRoutine initializer
#    (pdb_graph_am_methods, src/engine/tam/graph_tam.c) either names a
#    function whose body calls pdb_rls_lock_refuse(), or is listed in
#    EXEMPT below with the reason it reaches no row a caller did not
#    already pass the lock for.  An exemption the initializer no longer
#    holds is stale and fails too.  The call is not skipped in a parallel
#    worker, neither by a condition on the call nor by an earlier return:
#    with the leader not participating, the workers are the only readers.
# 2. pdb_row_security_restricts (plexaridb.c), the gate every store reader
#    passes, asks pdb_rls_lock_holds() before its superuser return.
# 3. cypher_visibility_build (cypher_visibility.c), the object by which the
#    store's readers judge a restricted caller's policies themselves,
#    declines while pdb_rls_lock_holds() answers true.
#
# check-rule-teeth.sh shows this check failing on each of these.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

TAM = "src/engine/tam/graph_tam.c"
PD = "src/engine/storage/plexaridb.c"
VIS = "src/query/cypher/cypher_visibility.c"

# Entries that need no lock of their own, and why.
EXEMPT = {
    "slot_callbacks": "names the slot type; reads no row",
    "scan_end": "ends a scan that scan_begin admitted",
    "scan_rescan": "restarts a scan that scan_begin admitted",
    "scan_getnextslot": "reads from a scan that scan_begin admitted",
    "scan_set_tidrange": "bounds a scan that scan_begin admitted",
    "scan_getnextslot_tidrange": "reads from a scan that scan_begin admitted",
    "parallelscan_estimate": "sizes shared memory; reads no row",
    "parallelscan_reinitialize": "restarts a parallel scan parallelscan_initialize admitted",
    "index_fetch_reset": "resets a fetch that index_fetch_begin admitted",
    "index_fetch_end": "ends a fetch that index_fetch_begin admitted",
    "index_fetch_tuple": "reads through a fetch that index_fetch_begin admitted",
    "tuple_tid_valid": "compares a position with the table's size; reads no row",
    "tuple_satisfies_snapshot": "judges a row the caller already read",
    "index_delete_tuples": "index maintenance; returns no row",
    "tuple_complete_speculative": "finishes an insert tuple_insert_speculative admitted",
    "finish_bulk_insert": "ends a bulk insert multi_insert admitted",
    "relation_vacuum": "maintenance; returns and changes no row",
    "scan_analyze_next_block": "ANALYZE, exempt: statistics, no row to a caller",
    "scan_analyze_next_tuple": "ANALYZE, exempt: statistics, no row to a caller",
    "relation_size": "a size for the planner; reads no row",
    "relation_needs_toast_table": "a property of the table; reads no row",
    "relation_estimate_size": "an estimate for the planner; reads no row",
    "scan_bitmap_next_block": "reads from a scan that scan_begin admitted",
    "scan_bitmap_next_tuple": "reads from a scan that scan_begin admitted",
    "scan_sample_next_block": "reads from a scan that scan_begin admitted",
    "scan_sample_next_tuple": "reads from a scan that scan_begin admitted",
}

def body_of(text, name):
    m = re.search(r"^" + re.escape(name) + r"\(", text, re.M)
    if not m:
        return None
    start = text.find("\n{", m.start())
    end = text.find("\n}", start)
    return text[start:end] if start >= 0 and end >= 0 else None

PARALLEL = re.compile(r"IsParallelWorker|IsInParallelMode|ParallelWorkerNumber|"
                      r"InitializingParallelWorker")

def worker_skip(body):
    # The statement around the first lock call, from the last ';', '{' or
    # '}' before it, names a parallel test; or an earlier 'if' naming one
    # returns before the call.
    at = body.find("pdb_rls_lock_refuse(")
    head = body[:at]
    stmt = head[max(head.rfind(";"), head.rfind("{"), head.rfind("}")) + 1:]
    if PARALLEL.search(stmt):
        return True
    for m in re.finditer(r"if\s*\(([^;{]*)\)\s*\{?\s*return\b", head):
        if PARALLEL.search(m.group(1)):
            return True
    return False

bad = []
tam = open(TAM).read()
m = re.search(r"static const TableAmRoutine pdb_graph_am_methods = \{(.*?)\n\};", tam, re.S)
if not m:
    bad.append(f"{TAM}: the pdb_graph_am_methods initializer is not found")
    entries = []
else:
    entries = re.findall(r"^\s*\.(\w+)\s*=\s*(\w+)\s*,", m.group(1), re.M)
seen = set()
for field, fn in entries:
    seen.add(field)
    if field == "type":
        continue
    if field in EXEMPT:
        continue
    b = body_of(tam, fn)
    if b is None:
        bad.append(f"{TAM}: .{field} names {fn}, whose definition is not found")
    elif "pdb_rls_lock_refuse(" not in b:
        bad.append(f"{TAM}: .{field} = {fn} reaches the graph's rows without "
                   "pdb_rls_lock_refuse(), and is not exempt")
    elif worker_skip(b):
        bad.append(f"{TAM}: .{field} = {fn} skips pdb_rls_lock_refuse() in a "
                   "parallel worker, where the workers may be the only readers")
for field in sorted(set(EXEMPT) - seen):
    bad.append(f"{TAM}: the exemption for .{field} names no entry of the initializer")

pd = open(PD).read()
b = body_of(pd, "pdb_row_security_restricts") or ""
lock = b.find("pdb_rls_lock_holds()")
su = b.find("if (superuser())")
if lock < 0 or su < 0 or lock > su:
    bad.append(f"{PD}: pdb_row_security_restricts must ask pdb_rls_lock_holds() "
               "before its superuser return")

vis = open(VIS).read()
b = body_of(vis, "cypher_visibility_build") or ""
if not re.search(r"if \(pdb_rls_lock_holds\(\)\)\s*return NULL;", b):
    bad.append(f"{VIS}: cypher_visibility_build must decline while pdb_rls_lock_holds()")

if bad:
    print("check-am-rls-lock: a way into the graph's rows skips the row-security record's lock:")
    print("\n".join("  " + x for x in bad))
    print("Call pdb_rls_lock_refuse(rel, ...) at the entry, or list it in EXEMPT in")
    print("scripts/check-am-rls-lock.sh with why it reaches no row the lock did not admit.")
    sys.exit(1)
gated = len([f for f, _ in entries if f != "type" and f not in EXEMPT])
print(f"check-am-rls-lock: {gated} access-method entries call the lock, "
      f"{len(EXEMPT)} are exempt with a reason; the store gate and the "
      "policy-judging reader ask it")
PY
