#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-distinct-neighbors.sh — a reader that means a set reads a set on both
# of its paths.
#
# THE CLASS
#
# A store run holds one entry per relationship, so a neighbor reached by a
# parallel or a reciprocal relationship repeats.  An algorithm whose SQL
# path says SELECT DISTINCT but whose store path reads the run as it is
# (core numbers, k-core, the similarity measures, the link predictors)
# answers one thing from the store and another from SQL, and which answer
# a caller gets depends on whether the backend has mapped the store.  The
# set of neighbors is what those measures are defined on, so the store
# path must read it through graphview_get_distinct_neighbors.
#
# WHAT IT FLAGS
#
#  1. a function under src/engine/ with a SELECT DISTINCT in its SQL and a
#     graphview_get_neighbors() on its store path;
#  2. graphview_get_distinct_neighbors not sorting the neighbors and
#     folding repeats into one.
#
# scripts/check-rule-teeth.sh mutates a copy of the tree to prove this
# check fails on each of these; it passes that copy's root as $1, as any
# caller may to check another tree.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob, re, sys

fails = []
FN = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*)\s*\(', re.M)
for path in glob.glob('src/engine/**/*.c', recursive=True):
    text = open(path, encoding='utf-8', errors='replace').read()
    if 'graphview_get_neighbors(' not in text or path.endswith('storage/graphview.c'):
        continue
    pos = [(m.start(), m.group(1)) for m in FN.finditer(text)]
    pos.append((len(text), None))
    for (a, name), (b, _) in zip(pos, pos[1:]):
        body = text[a:b]
        if 'graphview_get_neighbors(' in body and re.search(r'SELECT\s+(COUNT\()?DISTINCT', body):
            fails.append(f"{path}: {name}: its SQL path reads a set and its store path a "
                         "list; read graphview_get_distinct_neighbors()")

gv = open('src/engine/storage/graphview.c').read()
m = re.search(r'^graphview_get_distinct_neighbors\(.*?^\}', gv, re.M | re.S)
if not m or 'qsort(' not in m.group(0) or 'nbrs[r] != nbrs[w - 1]' not in m.group(0):
    fails.append("graphview_get_distinct_neighbors: must sort and fold")

if fails:
    print("check-distinct-neighbors: a reader answers differently on its two paths:")
    for f in fails:
        print("  " + f)
    sys.exit(1)
print("check-distinct-neighbors: ok")
PY
