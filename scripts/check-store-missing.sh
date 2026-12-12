#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-missing.sh -- a database that held a graph and lost its store
# files refuses, not reads empty.
#
# THE CLASS
#
# A loader that reads a missing base file as "no base yet: an empty one"
# answers every query with no rows and no error after a pg_upgrade that
# left the store behind, or in a copy of a template that held a graph.
#
# THE RULE (src/engine/csr/graph_store.c)
#
#  1. graph_store_load's no-base branch (ENOENT) calls gs_refuse_lost_store
#     before it returns.
#  2. gs_refuse_lost_store runs gs_lost_store_judge, which asks whether any
#     file of the database's store is in the directory, and when none is,
#     sums the node counts (pdb_label_count_base, pdb_label_count_deltas)
#     and the relationship counts (pdb_edge_types,
#     pdb_edge_type_count_deltas) and raises ERRCODE_DATA_CORRUPTED when
#     they are above zero.  check-staging-judged.sh holds the write path
#     to the same judgement.
#
# test/tap/t/047_store_missing.pl, 046_pg_upgrade_store.pl and
# 063_store_lost_first_write.pl hold the behaviour.  Pass a repository root to check another tree.  Exit 0 when
# clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

F = "src/engine/csr/graph_store.c"
raw = open(F, encoding="utf-8").read()
t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)


def body(name):
    m = re.search(r"^" + name + r"\(([^;{]*?)\)\s*\{", t, re.M)
    if not m:
        return None
    depth, j = 0, m.end() - 1
    while j < len(t):
        depth += {"{": 1, "}": -1}.get(t[j], 0)
        if depth == 0:
            break
        j += 1
    return t[m.end():j]


bad = []
load = body("graph_store_load")
if load is None or not re.search(r"if \(errno != ENOENT\)[^;]*;\s*gs_refuse_lost_store\(\);\s*return false;", load):
    bad.append(f"{F}: graph_store_load's no-base branch must call gs_refuse_lost_store before it "
               "returns an empty store")
r = body("gs_refuse_lost_store")
if r is None or "gs_lost_store_judge();" not in r:
    bad.append(f"{F}: gs_refuse_lost_store must run gs_lost_store_judge")
j = body("gs_lost_store_judge")
if j is None or "gs_store_has_any_file()" not in j \
   or 'gs_heap_sum("pdb_label_count_base", "count"' not in j \
   or 'gs_heap_sum("pdb_label_count_deltas", "delta"' not in j \
   or 'gs_heap_sum("pdb_edge_types", "count"' not in j \
   or 'gs_heap_sum("pdb_edge_type_count_deltas", "delta"' not in j \
   or "ERRCODE_DATA_CORRUPTED" not in j:
    bad.append(f"{F}: gs_lost_store_judge must look for the store's files, sum the node and "
               "relationship count tables and refuse when they count a graph")

if bad:
    print("check-store-missing: a lost store can read as an empty graph:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-store-missing: ok")
PY
