#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-staged-scans.sh -- no per-row reader scans the transaction's whole
# staging.
#
# THE CLASS
#
# A transaction's own store writes wait in its staging (gs_staged) until
# commit, and its readers must see them.  The readers that ask for the
# transaction's own nodes -- the touched set (the nodes whose base runs
# may be out of date), a key's candidates, "has it staged a node" -- run
# per row of a statement.  A reader that scans the whole staging makes a
# statement quadratic in the transaction's writes: each batch of
# relationships slows the next, and an UNWIND ... MERGE of new keys, whose
# every row stages a node the next rows probe, slows with every row.  So
# these readers use indexes over the staging: the staged node positions
# (gs_staged_npos), the staged value map (gs_snv) and the visible staged
# nodes (gs_stn_ids).  The edge-touched set (the nodes whose edges the
# transaction changed) takes only the entries staged since it last read
# the staging, rather than sorting every staged relationship's owner in
# again per row of a write-and-traverse.
#
# THE RULE (src/engine/csr/graph_store.c)
#
# A loop over the whole staging (`for (...; ... < gs_staged_count; ...)`)
# appears only in the functions below, each run once per commit, per
# rebuild, per scan or per SQL call, with why.  The edge-touched set is
# extended by the entries staged since it last read the staging (the
# staging only appends between two epochs, gs_staged_epoch).  A loop in any other
# function fails; so does an entry whose function no longer loops.
set -euo pipefail
cd "${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - <<'PY'
import re, sys

GS = "src/engine/csr/graph_store.c"
ALLOWED = {
    "gs_publish_staged": "the commit: every entry once",
    "gs_publish_solo": "the commit publishing for itself (gs_publish_staged): every entry once",
    "gs_group_fill": "the commit copying its entries into its request area, once",
    "gs_subxact_callback": "a savepoint's rollback rebuilds the indexes once",
    "gs_claim_recheck": "the commit's edge-identity recheck (gs_publish_staged), once",
    "gs_worker_adopt_staging": "a parallel worker adopts its leader's staging once",
    "graph_store_ship_staging": "a parallel leader ships its staging once a plan",
    "gs_delta_snapshot": "a neighbour read of the whole-graph readers, which run only "
                         "with nothing staged (graph_store_answers_snapshot)",
    "graph_store_view_extra_owners": "once per scan, at its begin",
    "gs_staged_edge_owners": "the staging from a position on: the edge-touched set reads "
                             "each entry once per staging epoch (from where it left off), and "
                             "the snapshot graph once per snapshot",
    "gs_et_staged_unexempt": "the staging from a position on, beside gs_staged_edge_owners: "
                             "the edge-touched set reads each entry once per staging epoch",
    "pdb_store_max_edge_id": "an SQL function, once per call",
}


def strip_comments(src):
    out, i, n = [], 0, len(src)
    while i < n:
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join("\n" if c == "\n" else " " for c in src[i:j]))
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        else:
            out.append(src[i])
            i += 1
    return "".join(out)


code = strip_comments(open(GS).read())
# function bodies: a name at the start of a line, its parameter list, then {
spans = []
for m in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)\s*\([^;{]*\)\s*\{", code, re.M):
    brace = code.find("{", m.start())
    i, depth = brace + 1, 1
    while i < len(code) and depth:
        depth += {"{": 1, "}": -1}.get(code[i], 0)
        i += 1
    spans.append((brace, i, m.group(1)))
LOOP = re.compile(r"for\s*\([^;]*;[^;]*<\s*gs_staged_count\b[^;]*;")
found = set()
bad = []
for m in LOOP.finditer(code):
    owner = next((name for a, z, name in spans if a <= m.start() < z), None)
    line = code.count("\n", 0, m.start()) + 1
    if owner is None:
        bad.append(f"{GS}:{line}: a loop over the whole staging outside any function body found")
        continue
    found.add(owner)
    if owner not in ALLOWED:
        bad.append(f"{GS}:{line}: {owner} loops over the whole staging; a reader runs per row "
                   "-- read gs_staged_npos / the staged maps, or list the function here with "
                   "why it runs once per commit, scan or call")
for name in sorted(set(ALLOWED) - found):
    bad.append(f"{GS}: {name} is listed but no longer loops over the staging: drop the entry")
if len(spans) < 500:
    bad.append(f"{GS}: only {len(spans)} function bodies found; the pattern broke")
if bad:
    print("check-staged-scans: a reader scans the transaction's whole staging:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-staged-scans: OK ({len(found)} functions loop over the staging, each listed)")
PY
