#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-snapshot-gate.sh -- a whole-graph algorithm answers from the
# graph store's base only when the base answers for the caller's snapshot.
#
# THE CLASS
#
# Whole-graph algorithms (PageRank, betweenness, closeness, the typed
# triangle count) list the base's nodes and walk its adjacency, reading no
# delta.  Taking that path whenever a store is loaded
# (graph_store_ensure_loaded) makes every write after
# pdb_graph_store_build() invisible to them: deleted nodes ranked, new
# ones missing, a deleted triangle still counted.  A GraphView consumer
# (the per-node triangle count, both clustering coefficients) must check
# more than the delta, too: a node-only write, a superseded mapping, and a
# base published after the caller's snapshot was taken.
#
# THE RULE
#
# 1. graph_store_answers_snapshot() (src/engine/csr/graph_store.c) is the
#    one predicate, and it declines (answers false, so the caller reads
#    through a view or SQL) unless every arm holds: the store is
#    loaded (graph_store_is_loaded) and current (graph_store_is_fresh); no
#    delta entry, staging or unfolded segment; no node write since the
#    build (graph_store_node_epoch_fresh); an MVCC active snapshot; and
#    the base published (loaded_build_time) before the snapshot's floor --
#    its statement's start, or its transaction's under REPEATABLE READ and
#    SERIALIZABLE.
# 2. graphview_default() (src/engine/storage/graphview.c) returns nothing
#    when row security restricts the caller, the base's view only when
#    graph_store_answers_snapshot(), and otherwise the snapshot graph's
#    view, or nothing (check-snapshot-graph.sh holds that graph).
# 3. In src/engine/storage/graph_analytics.c every whole-graph store reader
#    -- a graph_store_*_compute* call, graph_store_triangle_count_typed,
#    graph_store_get_all_nodes, graph_store_node_count, or the snapshot
#    graph's index count and ids -- sits inside an
#    if block whose condition requires !pdb_row_security_restricts() and
#    graph_store_answers_snapshot(); and every graph_store_ensure_loaded()
#    there is either in such a condition or followed, in its statement
#    block, by graphview_default(), whose NULL sends the caller to SQL.
# 4. In src/engine/csr/graph_store.c every SQL-callable function
#    (PG_FUNCTION_INFO_V1) that computes over the base -- it calls
#    graph_store_bfs, a graph_store_*_compute*, graph_store_triangle_count_typed
#    or graph_store_get_all_nodes -- calls graph_store_answers_snapshot()
#    before the first such call, and answers otherwise from SQL or refuses;
#    pdb_graph_store_pagerank computes nothing itself (it answers as
#    pdb_pagerank does, through SPI).
# 5. Anywhere in src/, a condition that asks whether the delta is empty
#    (graph_store_delta_count() compared with 0) asks the same of the fold
#    segments (graph_store_segments_pending()): a segment holds folded
#    entries the base does not, so a base-alone answer taken with segments
#    pending -- the count store's tallies, say -- misses their writes.  The
#    exceptions are listed in DELTA_ONLY with why.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, sys

root = sys.argv[1]
bad = []


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
        return f.read()


def strip(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


def body(t, name):
    m = re.search(r"^" + name + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if not m:
        return None
    i, depth = m.end(), 1
    while i < len(t) and depth:
        depth += {"{": 1, "}": -1}.get(t[i], 0)
        i += 1
    return t[m.end():i]


line = lambda t, pos: t.count("\n", 0, pos) + 1

# 1. the predicate
GS = "src/engine/csr/graph_store.c"
b = body(strip(read(GS)), "graph_store_answers_snapshot")
if b is None:
    bad.append(f"{GS}: graph_store_answers_snapshot() not found")
else:
    flat = " ".join(b.split())
    for arm, why in (
            (r"!graph_store_is_loaded\(\)", "the store loaded for this database (scope, overflow, graph)"),
            (r"!graph_store_is_fresh\(\)", "the mapped base current (no newer build)"),
            (r"graph_store_delta_count\(\) != 0", "no delta entry"),
            (r"graph_store_staged_count\(\) != 0", "no staging of this transaction's"),
            (r"graph_store_segments_pending\(\) != 0", "no unfolded segment"),
            (r"!graph_store_node_epoch_fresh\(\)", "no node write since the build"),
            (r"!ActiveSnapshotSet\(\) \|\| !IsMVCCSnapshot\(GetActiveSnapshot\(\)\)", "an MVCC active snapshot"),
            (r"snapshot_floor = IsolationUsesXactSnapshot\(\) \? GetCurrentTransactionStartTimestamp\(\) "
             r": GetCurrentStatementStartTimestamp\(\);", "the snapshot's floor (statement, or transaction under RR)"),
            (r"if \(gs\.loaded_build_time >= snapshot_floor\) return false;",
             "the base published before the snapshot was taken")):
        if not re.search(arm, flat):
            bad.append(f"{GS}: graph_store_answers_snapshot must test {why} ({arm})")
    if not re.search(r"return true; \}$", flat.strip()) or flat.count("return true;") != 1:
        bad.append(f"{GS}: graph_store_answers_snapshot must answer true only after every arm")

# 2. the default view
GV = "src/engine/storage/graphview.c"
b = body(strip(read(GV)), "graphview_default")
if b is None:
    bad.append(f"{GV}: graphview_default() not found")
else:
    flat = " ".join(b.split())
    if ("if (graph_store_answers_snapshot()) return &default_view;" not in flat or
            "return sg ? snapshot_view(sg) : NULL;" not in flat):
        bad.append(f"{GV}: graphview_default must return the base's view only when "
                   "graph_store_answers_snapshot(), else the snapshot graph's or NULL")
    if "if (pdb_row_security_restricts()) return NULL;" not in flat:
        bad.append(f"{GV}: graphview_default must return NULL when row security restricts the caller")

# 3. the analytics fast paths
GA = "src/engine/storage/graph_analytics.c"
t = strip(read(GA))
READERS = re.compile(r"\b(graph_store_\w*_compute\w*|graph_store_triangle_count_typed|"
                     r"graph_store_get_all_nodes|graph_store_node_count|"
                     r"graph_store_sg_index_count|graph_store_sg_index_ids)\s*\(")


def if_condition(t, brace):
    """The condition of the if whose block opens at t[brace] == '{', or None."""
    j = brace - 1
    while j >= 0 and t[j].isspace():
        j -= 1
    if j < 0 or t[j] != ")":
        return None
    depth, k = 0, j
    while k >= 0:
        if t[k] == ")":
            depth += 1
        elif t[k] == "(":
            depth -= 1
            if depth == 0:
                break
        k -= 1
    if k < 0 or not re.search(r"\bif\s*$", t[max(0, k - 10):k]):
        return None
    return " ".join(t[k + 1:j].split())


def enclosing_ifs(t, pos):
    """The conditions of the if statements whose braced blocks hold pos."""
    opens = []
    for m in re.finditer(r"[{}]", t[:pos]):
        if m.group(0) == "{":
            opens.append(m.start())
        elif opens:
            opens.pop()
    return [c for c in (if_condition(t, o) for o in opens) if c is not None]


# A restricted caller's runner computes over masks only inside
# algo_under_row_security, whose gate asks graph_store_answers_snapshot()
# (below, and check-store-row-security.sh pins the rest); each is passed to
# that gate and named nowhere else.
MASKED_RUNNERS = {"centrality_masked_run", "tri_typed_masked_run"}
FN_HEAD = re.compile(r"^(\w+)\s*\([^;{]*\)\s*\{", re.M)


def enclosing_fn(t, pos):
    heads = [h.group(1) for h in FN_HEAD.finditer(t[:pos])]
    return heads[-1] if heads else ""


for r in sorted(MASKED_RUNNERS):
    if body(t, r) is None:
        bad.append(f"{GA}: {r} is listed in MASKED_RUNNERS but not defined")
    for u in re.finditer(r"\b" + r + r"\b", t):
        head = t[max(0, u.start() - 120):u.start()]
        if re.search(r"^static bool\s*$", t[max(0, u.start() - 20):u.start()], re.M):
            continue
        if not re.search(r"algo_under_row_security\([^;]*$", head):
            bad.append(f"{GA}:{line(t, u.start())}: {r} named outside algo_under_row_security(...): "
                       "a masked runner must run only behind that gate")

n_readers = 0
for m in READERS.finditer(t):
    # skip declarations / prototypes
    pre = t[max(0, m.start() - 40):m.start()]
    if re.search(r"(extern|static)\s+[\w\s\*]*$", pre):
        continue
    n_readers += 1
    conds = enclosing_ifs(t, m.start())
    ok = any("graph_store_answers_snapshot()" in c and "!pdb_row_security_restricts()" in c
             for c in conds) or enclosing_fn(t, m.start()) in MASKED_RUNNERS
    if not ok:
        bad.append(f"{GA}:{line(t, m.start())}: {m.group(1)} outside an if requiring "
                   "!pdb_row_security_restricts() && graph_store_answers_snapshot(): it would "
                   "answer from a base the caller's snapshot does not see")
if n_readers < 10:
    bad.append(f"{GA}: found {n_readers} whole-graph store reader calls; expected the four "
               "algorithms' (a rename? update this check)")

# the entries that answer a restricted caller from the store under a
# visibility object, each held to it by check-store-row-security.sh
FILTERED_ENTRIES = {"pagerank_under_row_security", "algo_under_row_security",
                    "algo_view_under_row_security"}
n_ensure = 0
for m in re.finditer(r"graph_store_ensure_loaded\s*\(\s*\)", t):
    n_ensure += 1
    # in an if condition: the if whose '(' opens before it and whose block
    # opens after it
    cm = None
    for im in re.finditer(r"\bif\s*\(", t[max(0, m.start() - 200):m.start()]):
        cm = im
    in_cond = False
    if cm is not None:
        start = max(0, m.start() - 200) + cm.end() - 1
        depth, k = 0, start
        while k < len(t):
            if t[k] == "(":
                depth += 1
            elif t[k] == ")":
                depth -= 1
                if depth == 0:
                    break
            k += 1
        if k > m.start():
            in_cond = True
            cond_text = " ".join(t[start + 1:k].split())
            # a filtered entry reads the store only through a visibility
            # object (check-store-row-security.sh holds it), so its gate
            # needs the snapshot's base and not an unrestricted caller
            fn_heads = [h for h in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", t[:m.start()], re.M)]
            fn_name = fn_heads[-1].group(1) if fn_heads else ""
            if "graph_store_answers_snapshot()" not in cond_text or \
                    ("!pdb_row_security_restricts()" not in cond_text and
                     fn_name not in FILTERED_ENTRIES):
                bad.append(f"{GA}:{line(t, m.start())}: graph_store_ensure_loaded() gates a store path "
                           "without graph_store_answers_snapshot() and !pdb_row_security_restricts()")
    if in_cond:
        continue
    if not re.match(r"\s*;\s*\w+\s*=\s*graphview_default\(\)\s*;", t[m.end():m.end() + 200]):
        bad.append(f"{GA}:{line(t, m.start())}: graph_store_ensure_loaded() is neither in a gated "
                   "condition nor followed by graphview_default()")
if n_ensure < 8:
    bad.append(f"{GA}: found {n_ensure} graph_store_ensure_loaded() calls; expected 8 (update this check)")

# 4. graph_store.c's SQL-callable whole-graph readers
GSC = read(GS)
GSt = strip(GSC)
GS_READERS = re.compile(r"\b(graph_store_bfs|graph_store_\w*_compute\w*|graph_store_triangle_count_typed|"
                        r"graph_store_get_all_nodes)\s*\(")
n_sqlreaders = 0
for fn in re.findall(r"PG_FUNCTION_INFO_V1\((\w+)\)", GSt):
    b = body(GSt, fn)
    if b is None:
        continue
    m = GS_READERS.search(b)
    if not m:
        continue
    n_sqlreaders += 1
    gate = b.find("graph_store_answers_snapshot()")
    if gate < 0 or gate > m.start():
        bad.append(f"{GS}: {fn} calls {m.group(1)} without graph_store_answers_snapshot() first: "
                   "a SQL-callable reader would answer from a base the caller's snapshot does not see")
if n_sqlreaders < 1:
    bad.append(f"{GS}: found no SQL-callable whole-graph reader (pdb_graph_store_bfs?); update this check")
b = body(GSt, "graph_store_pagerank_pg")
if b is None or GS_READERS.search(b) or "plexaridb.pdb_pagerank(" not in b:
    bad.append(f"{GS}: graph_store_pagerank_pg must answer as pdb_pagerank (through SPI), computing "
               "nothing over the base itself")

# 5. a delta-empty test carries the segment test with it
DELTA_ONLY = {
    ("src/engine/csr/graph_store.c", "delta_append"):
        "the first delta entry of a transaction invalidates cached plans; not a base-alone test",
    ("src/engine/csr/graph_store.c", "gs_staged_reserve"):
        "the first staged entry of a transaction invalidates cached plans; not a base-alone test",
}
FN_START = re.compile(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", re.M)
n_delta_tests = 0
for dirpath, _, names in os.walk(os.path.join(root, "src")):
    for nm in names:
        if not nm.endswith(".c"):
            continue
        rel = os.path.relpath(os.path.join(dirpath, nm), root)
        t = strip(read(rel))
        if "graph_store_delta_count()" not in t:
            continue
        starts = [(m.start(), m.group(1)) for m in FN_START.finditer(t)]
        for m in re.finditer(r"graph_store_delta_count\(\)\s*[!=]=\s*0\b", t):
            fn = None
            for pos, name in starts:
                if pos < m.start():
                    fn = name
            if (rel, fn) in DELTA_ONLY:
                continue
            n_delta_tests += 1
            begin = max(t.rfind(c, 0, m.start()) for c in ";{}") + 1
            ends = [e for e in (t.find(c, m.end()) for c in ";{") if e >= 0]
            cond = t[begin:min(ends) if ends else len(t)]
            if "graph_store_segments_pending()" not in cond:
                bad.append(f"{rel}:{line(t, m.start())}: {fn} asks whether the delta is empty but not "
                           "whether fold segments are pending (graph_store_segments_pending())")
stale = [k for k in DELTA_ONLY if not os.path.exists(os.path.join(root, k[0]))
         or not re.search(r"^" + k[1] + r"\s*\(", read(k[0]), re.M)]
bad += [f"{k[0]}: {k[1]} is listed in DELTA_ONLY but no longer exists" for k in stale]

if bad:
    print("check-store-snapshot-gate: a whole-graph algorithm can answer from a base the "
          "caller's snapshot does not see:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-store-snapshot-gate: OK ({n_readers} store reader calls and {n_ensure} loads "
      "gated on graph_store_answers_snapshot)")
PY
