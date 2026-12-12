#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-undirected-far-end.sh -- an undirected hop tests the destination
# pattern on the end each row reached.
#
# THE CLASS
#
# An undirected expand that joins its destination through one end chosen
# for every row -- CASE WHEN e.from_node IN (sources) THEN e.to_node ELSE
# e.from_node END -- always picks to_node when both ends of an edge are
# sources, and tests the destination's labels and inline map on it alone.
# A distribution loop that then emits the edge in both directions,
# borrowing the reverse direction's far end from the input row, leaves
# that end untested: MATCH (a:P)-[:K]-(n {id: 1}) answers a pair whose n
# is not node 1, and with an unlabeled a, (a)-[:K]-(n:Y) keeps an end
# that is not a Y.
#
# THE RULE
#
# 1. No SQL under src/query chooses an endpoint with a CASE over a set of
#    sources (CASE WHEN x.from_node IN (...) / = ANY(...)).  A CASE over
#    one node (= %ld) picks that row's far end and is allowed.
# 2. Each undirected source build_expand_sql builds is a row per direction
#    naming the end it reaches (to_node AS far_node / from_node AS
#    far_node), and none drops the reverse direction of an edge whose both
#    ends are sources (NOT (from_node = ANY(...)), from_node <> ALL(...)).
# 3. The expand's distribution loop takes a BOTH row's source as the end
#    opposite the row's n (dst_node_id), once, and never borrows an input
#    row's value as the destination.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

bad = []


def strip_comments(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


def functions(t):
    out = []
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end(), 1
        while i < len(t) and depth:
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        out.append((m.group(1), m.start(), i))
    return out


line = lambda t, pos: t.count("\n", 0, pos) + 1

files = [f for f in subprocess.run(["git", "ls-files", "src/query"], capture_output=True,
                                   text=True, check=True).stdout.split()
         if f.endswith(".c")]

# 1. no CASE over a set of sources picks an endpoint
SET_CASE = re.compile(r"CASE\s+WHEN\s+\w+\.(from|to)_node\s+(IN\s*\(|=\s*ANY\s*\(|<>\s*ALL\s*\()")
for f in files:
    t = strip_comments(open(f).read())
    # the SQL is spread over adjacent literals: join them
    joined = re.sub(r'"\s*\n\s*"', "", t)
    for m in SET_CASE.finditer(joined):
        bad.append(f"{f}: an endpoint chosen by a CASE over a set of sources "
                   f"(`{joined[m.start():m.start() + 60].strip()}...`): it is one end for "
                   "every row; join each direction's far end instead")

T = "src/query/cypher/cypher_exec_traverse.c"
tt = strip_comments(open(T).read())
tf = functions(tt)
bes = next((tt[s:e] for n, s, e in tf if n == "build_expand_sql"), None)
if bes is None:
    bad.append(f"{T}: build_expand_sql not found")
else:
    joined = re.sub(r'"\s*\n\s*"', "", bes)
    fwd = len(re.findall(r"to_node AS far_node", joined))
    rev = len(re.findall(r"from_node AS far_node", joined))
    if fwd < 3 or rev < 3:
        bad.append(f"{T}: build_expand_sql's undirected sources (prepared, store topology, "
                   f"literal) do not each name the end a row reaches ({fwd} forward, "
                   f"{rev} reverse; 3 each expected)")
    for pat in (r"NOT\s*\(\s*from_node\s*=\s*ANY", r"from_node\s*<>\s*ALL\s*\(",
                r"NOT\s*\(\s*from_node\s+IN\b"):
        for m in re.finditer(pat, joined):
            bad.append(f"{T}: build_expand_sql drops the reverse direction of an edge whose "
                       f"both ends are sources (`{joined[m.start():m.start() + 40]}`)")

# 3. the distribution loop: the near end, once; no borrowed destination
m = re.search(r"if\s*\(\s*exp->direction\s*==\s*CYP_REL_BOTH\s*\)\s*\{([^{}]*)\}\s*else\s*\{\s*"
              r"lookup_ids\[num_lookups\+\+\]\s*=\s*match_src_id", tt)
if not m:
    bad.append(f"{T}: the expand's distribution loop no longer chooses a BOTH row's source "
               "in one place")
else:
    blk = m.group(1)
    if blk.count("lookup_ids[num_lookups++]") != 1 or "dst_node_id" not in blk:
        bad.append(f"{T}: the distribution loop looks a BOTH row up by more than the end "
                   "opposite its n (dst_node_id)")
for mm in re.finditer(r"eff_dst_jb\s*=\s*child_rs->rows", tt):
    bad.append(f"{T}:{line(tt, mm.start())}: a destination borrowed from an input row: "
               "the SQL row's n is the end reached")

if bad:
    print("check-undirected-far-end: an undirected hop tests another end than it reached:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-undirected-far-end: OK (each undirected source names the end a row reaches; "
      "the loop reads it)")
PY
