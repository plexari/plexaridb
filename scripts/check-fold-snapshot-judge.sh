#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-fold-snapshot-judge.sh — a store build folds a change into the
# base only when every snapshot of the building backend sees it.
#
# The building backend maps the base it publishes, so every snapshot it
# still holds reads the folded changes as base rows: the active snapshot,
# and the older snapshot of an outer statement or an open cursor.  The
# backend's xmin only bounds those, and cannot tell an older snapshot from
# the active one when their xmins agree.  So the executor hooks in
# src/engine/csr/graph_store.c list every running query's snapshot, and
# the fold asks each one.  This gate holds the parts that make the list
# complete and the judge read it:
#
#   1. The ExecutorStart hook adds the query's es_snapshot with its
#      subtransaction id; the ExecutorEnd hook removes the entry by its
#      query descriptor, not from the top of the list (two cursors close
#      in either order).
#   2. The transaction callback empties the list at commit and abort, and
#      the subtransaction callback drops the entries of an aborted
#      subtransaction: a query that failed never reached ExecutorEnd, and
#      its snapshot is gone.  Both are registered with the hooks, and the
#      hooks are installed at load (plexaridb_init.c).
#   3. gs_own_snapshots_see asks the active snapshot and every listed one
#      (XidInMVCCSnapshot), and gs_fold_admits, through which every fold
#      admission passes, calls it.  No other function asks the active
#      snapshot so, and no fold or admission function reads
#      XidInMVCCSnapshot or MyProc->xmin itself.
#   4. The gap the list leaves: a snapshot C code registers itself and
#      scans a graph table under, outside an executor, is not listed.  The
#      functions that do so (a table, heap, index or catalog scan beside
#      RegisterSnapshot, outside the access method) are named in KNOWN_SCANS with why none
#      spans a build; a new one fails here until it is reviewed.
#   5. The same list shape elsewhere: the column-pruning frames in
#      src/engine/tam/tam_columns.c (one per running query, saying whether
#      it reads the node properties) are removed by query descriptor in
#      col_ExecutorEnd, never popped from the top, and a subtransaction's
#      abort drops its frames.  A pop there drops a cursor still open's
#      frame, and that cursor then builds whole rows.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import glob, re, sys

GS = "src/engine/csr/graph_store.c"
INIT = "src/runtime/init/plexaridb_init.c"
src = open(GS, encoding="utf-8").read()
problems = []

# A function that scans a table under a snapshot it registered itself,
# with why the scan cannot outlive a build it calls.
KNOWN_SCANS = {
    ("src/engine/csr/graph_store.c", "gs_identity_read_row"):
        "reads one catalog row and returns; calls no build",
    ("src/engine/csr/graph_store.c", "graph_store_build_pg"):
        "the build's own read, which ends before it publishes",
    ("src/engine/csr/graph_store.c", "gs_staged_node_ids"):
        "a build reads the ids of the staged nodes it leaves; the scan ends before the build "
        "folds or publishes",
    ("src/engine/storage/label_counts.c", "lc_registry_scan"):
        "reads the label registry and returns; calls no build",
    ("src/engine/storage/plexaridb.c", "rel_holds_departed_row"):
        "probes one relation for a row and returns; calls no build",
    ("src/engine/csr/graph_store.c", "graph_store_node_has_edges_in_graph"):
        "probes the scope index for one node's edges and returns; calls no build",
    ("src/engine/storage/plexaridb.c", "key_rows_held"):
        "probes a key's index for rows and returns; calls no build",
    ("src/engine/storage/plexaridb.c", "rls_record_check"):
        "reads the row-security record and returns; calls no build",
}


def body(name):
    m = re.search(r"^(?:\w[\w \*]*?[ \*])?%s\s*\([^;{]*?\)\s*\n\{(.*?)\n\}" % re.escape(name), src, re.S | re.M)
    return m.group(1) if m else None


def strip_comments(t):
    t = re.sub(r"/\*.*?\*/", " ", t, flags=re.S)
    return re.sub(r"//[^\n]*", " ", t)


start = body("gs_live_ExecutorStart")
end = body("gs_live_ExecutorEnd")
remove = body("gs_live_remove")
xact = body("gs_live_xact_callback")
subxact = body("gs_live_subxact_callback")
install = body("graph_store_install_snapshot_hooks")
judge = body("gs_own_snapshots_see")
admits = body("gs_fold_admits")

for name, b in (("gs_live_ExecutorStart", start), ("gs_live_ExecutorEnd", end),
                ("gs_live_remove", remove), ("gs_live_xact_callback", xact),
                ("gs_live_subxact_callback", subxact),
                ("graph_store_install_snapshot_hooks", install),
                ("gs_own_snapshots_see", judge), ("gs_fold_admits", admits)):
    if b is None:
        problems.append(f"{GS} has no function {name}")
if problems:
    for p in problems:
        print("FAIL: " + p)
    sys.exit(1)

start, end, remove, xact, subxact, install, judge, admits = map(
    strip_comments, (start, end, remove, xact, subxact, install, judge, admits))

# 1. The list is filled at start and emptied by identity at end.
if not re.search(r"\.snapshot\s*=\s*queryDesc->estate->es_snapshot", start) or \
   not re.search(r"\.subid\s*=\s*GetCurrentSubTransactionId\(\)", start) or \
   not re.search(r"gs_live_n\+\+", start):
    problems.append("gs_live_ExecutorStart does not add the query's snapshot and subtransaction id")
if not re.search(r"standard_ExecutorStart|gs_prev_ExecutorStart", start):
    problems.append("gs_live_ExecutorStart does not chain to the executor")
if not re.search(r"gs_live_remove\s*\(\s*queryDesc\s*\)", end):
    problems.append("gs_live_ExecutorEnd does not remove its query's entry")
if not re.search(r"standard_ExecutorEnd|gs_prev_ExecutorEnd", end):
    problems.append("gs_live_ExecutorEnd does not chain to the executor")
if not re.search(r"gs_live\[i\]\.qd\s*==\s*qd", remove) or "memmove" not in remove:
    problems.append("gs_live_remove does not remove by query descriptor "
                    "(a stack pop drops another cursor's entry)")
if re.search(r"palloc|repalloc|MemoryContextAlloc", remove + end):
    problems.append("a removal allocates; the array grows before an entry is added")
grow = start.find("gs_live_n >= gs_live_cap")
chained = max(start.find("standard_ExecutorStart(queryDesc"), start.find("gs_prev_ExecutorStart(queryDesc"))
push = start.find("gs_live[gs_live_n].qd")
if not re.search(r"repalloc|MemoryContextAlloc", start) or grow < 0 or \
   not (chained < grow < push):
    problems.append("gs_live_ExecutorStart does not grow the array after the executor starts and "
                    "before the entry is added (queries a start runs may take slots)")

# 2. Abort and commit empty it; a subtransaction's abort drops its entries.
for ev in ("XACT_EVENT_COMMIT", "XACT_EVENT_ABORT", "XACT_EVENT_PARALLEL_ABORT", "XACT_EVENT_PREPARE"):
    if ev not in xact:
        problems.append(f"gs_live_xact_callback does not empty the list at {ev}")
if not re.search(r"gs_live_n\s*=\s*0", xact):
    problems.append("gs_live_xact_callback does not empty the list")
if "SUBXACT_EVENT_ABORT_SUB" not in subxact or not re.search(r"\.subid\s*<\s*mySubid", subxact):
    problems.append("gs_live_subxact_callback does not drop an aborted subtransaction's entries")
for need in ("ExecutorStart_hook = gs_live_ExecutorStart", "ExecutorEnd_hook = gs_live_ExecutorEnd",
             "RegisterXactCallback(gs_live_xact_callback", "RegisterSubXactCallback(gs_live_subxact_callback"):
    if need not in install:
        problems.append(f"graph_store_install_snapshot_hooks does not do {need}")
if "graph_store_install_snapshot_hooks()" not in strip_comments(open(INIT, encoding="utf-8").read()):
    problems.append(f"{INIT} does not install the snapshot hooks")

# 3. The judge asks every listed snapshot, and every admission goes through it.
if not re.search(r"for\s*\([^)]*gs_live_n[^)]*\)\s*\n?\s*if\s*\(\s*XidInMVCCSnapshot\s*\(\s*xid\s*,\s*gs_live\[i\]\.snapshot\s*\)",
                 judge):
    problems.append("gs_own_snapshots_see does not ask every running query's snapshot")
if not re.search(r"XidInMVCCSnapshot\s*\(\s*xid\s*,\s*GetActiveSnapshot\(\)\s*\)", judge):
    problems.append("gs_own_snapshots_see does not ask the active snapshot")
if "gs_own_snapshots_see(xid)" not in admits:
    problems.append("gs_fold_admits does not call gs_own_snapshots_see")
for fm in re.finditer(r"^(?:\w[\w \*]*?[ \*])?(\w+)\s*\(([^;{]*?)\)\s*\n\{(.*?)\n\}", src, re.S | re.M):
    name, b = fm.group(1), strip_comments(fm.group(3))
    if name != "gs_fold_horizon_others" and "gs_fold_horizon_others()" in b and \
       "gs_fold_admits(" not in b:
        problems.append(f"{GS}: {name} reads the other sessions' bound without admitting through "
                        "gs_fold_admits, which also asks this backend's snapshots")
    if name not in ("gs_fold_admits",) and "gs_own_snapshots_see(" in b:
        problems.append(f"{GS}: {name} calls gs_own_snapshots_see; admissions go through gs_fold_admits")
if "IsParallelWorker()" not in admits:
    problems.append("gs_fold_admits does not refuse a parallel worker, whose list lacks the leader's queries")
for fm in re.finditer(r"^(?:\w[\w \*]*?[ \*])?(\w+)\s*\(([^;{]*?)\)\s*\n\{(.*?)\n\}", src, re.S | re.M):
    name, b = fm.group(1), strip_comments(fm.group(3))
    if name == "gs_own_snapshots_see":
        continue
    if re.search(r"XidInMVCCSnapshot\s*\([^;]*GetActiveSnapshot\(\)", b) or \
       (re.search(r"fold|admit", name) and re.search(r"XidInMVCCSnapshot\s*\(|MyProc->xmin", b)):
        problems.append(f"{GS}: {name} judges this backend's snapshots itself; a fold asks them "
                        "only through gs_own_snapshots_see, which also asks every running query's")

# 4. Scans under a snapshot registered outside an executor.
found = set()
for f in sorted(glob.glob("src/**/*.c", recursive=True)):
    if f.startswith("src/engine/tam/"):
        continue
    t = open(f, encoding="utf-8", errors="replace").read()
    if "RegisterSnapshot" not in t:
        continue
    for fm in re.finditer(r"^(?:\w[\w \*]*?[ \*])?(\w+)\s*\(([^;{]*?)\)\s*\n\{(.*?)\n\}", t, re.S | re.M):
        b = strip_comments(fm.group(3))
        if re.search(r"\b(table_beginscan\w*|heap_beginscan|index_beginscan|systable_beginscan\w*)\s*\(", b) \
           and "RegisterSnapshot" in b:
            found.add((f, fm.group(1)))
for f, fn in sorted(found - set(KNOWN_SCANS)):
    problems.append(f"{f}: {fn} scans under a snapshot it registered, which the fold's list "
                    "does not hold; add it to KNOWN_SCANS with why it never spans a build")
for f, fn in sorted(set(KNOWN_SCANS) - found):
    problems.append(f"KNOWN_SCANS names {f}: {fn}, which no longer scans so; remove it")

# 5. The column frames are removed by identity too.
TC = "src/engine/tam/tam_columns.c"
tc = open(TC, encoding="utf-8").read()
m = re.search(r"^col_ExecutorEnd\s*\([^;{]*?\)\s*\n\{(.*?)\n\}", tc, re.S | re.M)
cend = strip_comments(m.group(1)) if m else None
if cend is None:
    problems.append(f"{TC} has no function col_ExecutorEnd")
else:
    if re.search(r"list_delete_last\s*\(\s*col_frames|llast\s*\(\s*col_frames", cend):
        problems.append(f"{TC}: col_ExecutorEnd pops frames from the top of the list "
                        "(a stack pop drops another cursor's frame)")
    if not (re.search(r"->qd\s*==\s*queryDesc", cend) and
            re.search(r"list_delete_nth_cell\s*\(\s*col_frames|list_delete_cell\s*\(\s*col_frames|"
                      r"foreach_delete_current\s*\(\s*col_frames", cend)):
        problems.append(f"{TC}: col_ExecutorEnd does not remove its own frame by query descriptor")
    if not re.search(r"standard_ExecutorEnd|prev_ExecutorEnd", cend):
        problems.append(f"{TC}: col_ExecutorEnd does not chain to the executor")
m = re.search(r"^col_subxact_callback\s*\([^;{]*?\)\s*\n\{(.*?)\n\}", tc, re.S | re.M)
if not (m and "SUBXACT_EVENT_ABORT_SUB" in m.group(1) and re.search(r"->subid\s*>=\s*mySubid", m.group(1))):
    problems.append(f"{TC}: col_subxact_callback does not drop an aborted subtransaction's frames")

if problems:
    for p in problems:
        print("FAIL: " + p)
    print("      A build folds a change only when every snapshot of the building")
    print("      backend sees it: the active one and every running query's.")
    sys.exit(1)
print(f"OK: the fold asks every running query's snapshot; {len(found)} registered-snapshot scans named.")
PY
