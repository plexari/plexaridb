#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-enumeration-caps.sh -- no algorithm answers from a silently
# truncated clique enumeration.
#
# THE CLASS
#
# A clique enumeration that stops silently at a fixed cap answers from
# part of the graph.  A maximum clique size taken over the first 10,000
# maximal cliques stored answers 2 for 10,001 disjoint pairs and a
# triangle; a hyperedge list, a set of percolation communities or a
# per-node clique count cut off at a cap is wrong without a word.  Two
# functions that enumerate the same cliques separately can also disagree:
# a hypergraph degree counted from its own 3- and 4-clique enumeration
# gives a member of a 5-clique degree 0, though the hyperedge detection
# lists that clique.
#
# WHAT IT FLAGS (src/engine/)
#
#  1. A fixed clique cap: a MAX_CLIQUES macro, or a max_cliques variable
#     set from a number (`max_cliques = 5000`, `if (max_cliques > 10000)
#     max_cliques = 10000`).  A count the caller passes is the only cap.
#  2. pdb_maximum_clique_size storing cliques (state.cliques set to an
#     allocation) instead of only sizing them (state.cliques = NULL,
#     state.best), and bron_kerbosch without the pruning bound
#     (R_size + P_size <= best).
#  3. pdb_find_cliques, whose max_cliques is its parameter, not saying
#     when it stopped: it must raise an ereport(NOTICE) on
#     state.truncated.
#  4. hyper_maximal_cliques (the hyperedge enumeration) and
#     find_k_cliques with a cap: their arrays grow (repalloc) instead.
#     The minimum hyperedge size has no upper clamp (hyper_min_size never
#     bounds its argument from above).
#  5. pdb_hyperedge_detect or pdb_hypergraph_degree answering from an
#     enumeration of its own: each calls hyper_load_graph and
#     hyper_maximal_cliques, and neither reads the adjacency matrix itself.
#
# test/sql/plexaridb_algorithms.sql ("Clique enumerations answer from
# every clique, or say they could not") runs a graph with 19,683 maximal
# cliques beside a larger one through all four; "Hypergraph degree counts
# the hyperedges the detection lists" holds the degree to the grouped
# detection for every minimum from 2 to 11, on the SQL path and from the
# store after a build.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re

def strip(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)

def body(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None
    i, d = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            d += 1
        elif t[j] == "}":
            d -= 1
            if d == 0:
                return t[i:j + 1]
    return None

bad = []
for path in sorted(glob.glob("src/engine/**/*.c", recursive=True)):
    t = strip(open(path, encoding="utf-8", errors="replace").read())
    for m in re.finditer(r"#\s*define\s+MAX_CLIQUES\b|\bmax_cliques\s*=\s*[0-9]|"
                         r"\bmax_cliques\s*>\s*[0-9]+\s*\)\s*max_cliques\s*=", t):
        line = t.count("\n", 0, m.start()) + 1
        bad.append(f"{path}:{line}: a fixed clique cap -- enumerate every clique, or take "
                   "the cap as a parameter and say when it stopped")

CD = "src/engine/algorithms/structure/clique_detection.c"
cd = strip(open(CD).read())
mc = body(cd, "pdb_maximum_clique_size") or ""
if not re.search(r"state\.cliques\s*=\s*NULL\s*;", mc) or re.search(r"state\.cliques\s*=\s*\(?\s*Clique", mc) \
        or "state.best" not in mc:
    bad.append(f"{CD}: pdb_maximum_clique_size must size (state.cliques = NULL, state.best), "
               "never answer from stored cliques")
bk = body(cd, "bron_kerbosch") or ""
if not re.search(r"R_size\s*\+\s*P_size\s*<=\s*state->best", bk):
    bad.append(f"{CD}: bron_kerbosch lost the sizing bound (R_size + P_size <= best)")
if not re.search(r"state->truncated\s*=\s*true", bk):
    bad.append(f"{CD}: bron_kerbosch does not record that a listing stopped at its cap")
fc = body(cd, "pdb_find_cliques") or ""
if not re.search(r"PG_GETARG_INT32\s*\(\s*1\s*\)", fc) or \
        not re.search(r"if\s*\(\s*state\.truncated\s*\)\s*ereport\s*\(\s*NOTICE", fc):
    bad.append(f"{CD}: pdb_find_cliques must take its cap as a parameter and NOTICE when it stopped")

HG = "src/engine/storage/hypergraph.c"
hg = strip(open(HG).read())
mc = body(hg, "hyper_maximal_cliques") or ""
if not re.search(r"repalloc(_huge)?\(out->start", mc) or not re.search(r"repalloc(_huge)?\(out->data", mc) \
        or re.search(r"(count|depth)\s*>=?\s*\w+\s*\)\s*(break|return)", mc):
    bad.append(f"{HG}: hyper_maximal_cliques must list every maximal clique (arrays grow, no cap)")
ms = body(hg, "hyper_min_size") or ""
if not ms or re.search(r"\barg\s*>|\d\s*<\s*arg\b|\bMin\s*\(", ms):
    bad.append(f"{HG}: hyper_min_size must not clamp the minimum from above")
for fn in ("pdb_hyperedge_detect", "pdb_hypergraph_degree"):
    fb = body(hg, fn) or ""
    if not re.search(r"\bhyper_load_graph\s*\(", fb) or not re.search(r"\bhyper_maximal_cliques\s*\(", fb) \
            or re.search(r"\badj\s*\[", fb):
        bad.append(f"{HG}: {fn} must answer from hyper_load_graph and hyper_maximal_cliques, "
                   "the one enumeration, not one of its own")
CP = "src/engine/algorithms/community/clique_percolation.c"
fk = body(strip(open(CP).read()), "find_k_cliques") or ""
if "repalloc(cliques" not in fk or re.search(r"count\s*>=\s*\w+", fk):
    bad.append(f"{CP}: find_k_cliques must enumerate every k-clique (the array grows, no cap)")

if bad:
    print("check-enumeration-caps: an answer from a silently truncated clique enumeration:")
    for b in bad:
        print("  " + b)
    raise SystemExit(1)
print("OK -- every clique enumeration answers from every clique, or its caller's cap says it stopped")
PY
