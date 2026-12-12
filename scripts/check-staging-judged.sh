#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-staging-judged.sh -- a write judges a lost store before it stages
# a change.
#
# THE CLASS
#
# A database with no store file whose counts say it holds a graph has lost
# its store: a copy of a template that held one, an upgrade that left the
# store directory behind.  The check refuses it while no store file
# exists.  A write's staged changes create the journal at commit, and once
# any store file exists the check passes for good, so a write that staged
# a change before the check ran would hide the lost graph from every later
# answer.  A write that asks the store about the id it writes runs the
# read path's check before it stages; nothing holds a write path to make
# that lookup, so the staging judges on its own.
#
# THE RULE (src/engine/csr/graph_store.c)
#
# 1. Every function that grows the staged changes (gs_staged_count++,
#    ++gs_staged_count, gs_staged_count += ...) calls gs_staging_judge()
#    before it.  The one exemption: gs_worker_adopt_staging takes a
#    parallel worker's staging into its leader, whose own staging judged.
# 2. gs_staging_judge() runs gs_lost_store_judge() unless this backend has
#    judged or is a parallel worker; the testing switch that turns the
#    read path's judgement off does not reach it.
# 3. gs_lost_store_judge() reads the node counts (pdb_label_count_base,
#    pdb_label_count_deltas) and the relationship counts (pdb_edge_types,
#    pdb_edge_type_count_deltas) under a pushed copy of the snapshot whose
#    command id is the transaction's first (FirstCommandId): a row the
#    transaction inserted is not counted, and a row it updated or deleted
#    is counted at its earlier value.  The snapshot copied is the active
#    one, else the transaction snapshot: the judgement never defers for
#    want of one.
# Pass a repository root to check another tree (scripts/check-rule-teeth.sh
# does, on a mutated copy).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, sys

root = sys.argv[1]
GS = "src/engine/csr/graph_store.c"
EXEMPT = {"gs_worker_adopt_staging"}
bad = []

with open(os.path.join(root, GS), encoding="utf-8", errors="replace") as f:
    src = f.read()


def strip(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


t = strip(src)


def functions(t):
    """Each top-level function definition: (name, body)."""
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end(), 1
        while i < len(t) and depth:
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        yield m.group(1), t[m.end():i]


GROW = re.compile(r"gs_staged_count\s*\+\+|\+\+\s*gs_staged_count|gs_staged_count\s*\+=")
ADOPT = re.compile(r"gs_staged_count\s*=\s*hdr->count")
bodies = {}
for name, b in functions(t):
    bodies[name] = b
    grow = GROW.search(b) or ADOPT.search(b)
    if not grow or name in EXEMPT or name in ("gs_staging_judge",):
        continue
    judge = b.find("gs_staging_judge()")
    if judge < 0 or judge > grow.start():
        bad.append(f"{GS}: {name}() grows the staged changes without calling "
                   "gs_staging_judge() first")
for name in EXEMPT:
    if name not in bodies:
        bad.append(f"{GS}: the exemption {name}() is not defined; take it off the list")

flat = lambda b: " ".join(b.split())
nospace = lambda b: re.sub(r"\s+", "", b)
b = bodies.get("gs_staging_judge")
if b is None:
    bad.append(f"{GS}: gs_staging_judge() not found")
elif not re.fullmatch(r"if\(gs_store_presence_judged\|\|IsParallelWorker\(\)\)\{?return;\}?"
                      r"gs_lost_store_judge\(\);\}", nospace(b)):
    bad.append(f"{GS}: gs_staging_judge() must run gs_lost_store_judge() unless judged "
               "or in a parallel worker, and nothing else")

b = bodies.get("gs_lost_store_judge")
if b is None:
    bad.append(f"{GS}: gs_lost_store_judge() not found")
else:
    nb = nospace(b)
    for rel, col in (("pdb_label_count_base", "count"), ("pdb_label_count_deltas", "delta"),
                     ("pdb_edge_types", "count"), ("pdb_edge_type_count_deltas", "delta")):
        if f'gs_heap_sum("{rel}","{col}",snap)' not in nb:
            bad.append(f"{GS}: gs_lost_store_judge() must sum {rel}.{col} "
                       "through gs_heap_sum under snap")
    m = re.search(r"PushCopiedSnapshot\(ActiveSnapshotSet\(\)\?GetActiveSnapshot\(\):"
                  r"GetTransactionSnapshot\(\)\);snap=GetActiveSnapshot\(\);"
                  r"snap->curcid=FirstCommandId;(.*?)PopActiveSnapshot\(\);", nb)
    if not m:
        bad.append(f"{GS}: gs_lost_store_judge() must read the counts as of the transaction's "
                   "first command: a pushed copy of the active snapshot, else the transaction "
                   "snapshot, with curcid = FirstCommandId, popped after the sums")
    elif m.group(1).count("gs_heap_sum(") != 4 or "snap=" in m.group(1):
        bad.append(f"{GS}: gs_lost_store_judge() must take all four sums under that copy")
    if "!ActiveSnapshotSet()" in nb:
        bad.append(f"{GS}: gs_lost_store_judge() must not defer for want of an active snapshot")

if bad:
    print("check-staging-judged: FAIL")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-staging-judged: OK")
PY
