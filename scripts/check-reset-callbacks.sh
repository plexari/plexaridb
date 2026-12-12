#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-reset-callbacks.sh -- a full cache reset is never read as news of
# what a cache holds.
#
# THE CLASS
#
# A backend that falls behind the shared invalidation queue -- another
# database's large GRANT overflows it -- loses the messages it missed and
# takes a full cache reset instead: every relcache callback is called with
# relid InvalidOid (every syscache callback with hash value 0).  The reset
# says nothing about any one table.  A callback may drop its cache on it,
# so the next use reads again, but a callback that turns it into an answer
# held for the rest of the statement -- "the catalog changed, the
# one-graph fast path is off" -- makes every backend in the cluster
# decline its fast paths whenever any database floods the queue.
#
# THE RULE
#
#  1. Every function registered with CacheRegisterRelcacheCallback or
#     CacheRegisterSyscacheCallback in src/ or enterprise/ is listed in
#     CALLBACKS below, with what it does on a reset.  A new callback fails
#     until it is listed.
#  2. No callback sets a flag in STATEMENT_FLAGS (an answer that holds for
#     the rest of the statement) on a reset.  The graph catalog's callback
#     (src/engine/storage/plexaridb.c) tests relid == InvalidOid first and
#     sets only graph_catalog_reset there; graph_catalog_stale is set for
#     pdb_graphs alone.
#  3. A pending reset is answered by a re-read: junction_fastpath_answer
#     answers no on a stale cache before anything else, calls
#     graph_catalog_revalidate when a reset is pending, and answers
#     fastpath_value && graph_catalog_revalidated && !graph_catalog_stale;
#     junction_fastpath_catalog answers through it, from the cache and
#     after a fill alike, and its fill leaves a pending reset pending (the
#     fill reads under the statement's snapshot); pdb_graph_catalog_refresh
#     keeps a pending reset across the caches it drops.
#     graph_catalog_revalidate clears the reset flag before it reads, reads
#     under the latest snapshot (GetLatestSnapshot, guarded by
#     ActiveSnapshotSet and refused in parallel mode), only narrows
#     graph_catalog_revalidated, and never writes fastpath_value.
#     pdb_graph_catalog_caches_reset clears the reset and the re-read.
#
# The isolation spec catalog_cache_reset holds the behaviour.  Pass a
# repository root to check another tree.  Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, re, sys

CALLBACKS = {
    "graph_catalog_relcache_callback": "a reset marks graph_catalog_reset, which the next "
                                       "answer re-reads (rule 2 and 3)",
    "vis_reset_rel": "drops the store filter's edge cache; the next use rebuilds it",
    "vis_reset_sys": "drops the store filter's edge cache; the next use rebuilds it",
    "vis_roles_changed": "marks the roles unsettled; the next read compares them "
                         "(check-shared-catalog-callbacks)",
    "scope_cols_invalidate": "forgets the scope columns' relation; the next use resolves it",
    "lc_registry_callback": "drops the count registry; the next use reads it",
    "gs_identity_relcache_cb": "forgets the store identity or asks for a recheck",
    "write_rules_relcache_cb": "drops the no-rules answer; the next write opens the tables",
    "gc_relcache_callback": "drops the declared constraints; the next use reads them",
    "ext_relcache_callback": "drops the external tables' plans; the next read reloads them",
    "pdb_ext_nsp_inval": "forgets the extension's schema; the next use looks it up",
}
STATEMENT_FLAGS = ["graph_catalog_stale"]


def load(f):
    raw = open(f, encoding="utf-8", errors="replace").read()
    raw = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S)
    return re.sub(r"//[^\n]*", "", raw)


def body(t, name):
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
files = sorted(set(glob.glob("src/**/*.c", recursive=True) + glob.glob("enterprise/**/*.c", recursive=True)))
texts = {f: load(f) for f in files}
found = 0
for f, t in texts.items():
    for m in re.finditer(r"CacheRegister(?:Relcache|Syscache)Callback\(\s*(?:\w+\s*,\s*)?(\w+)\s*,", t):
        fn = m.group(1)
        found += 1
        if fn not in CALLBACKS:
            line = t.count("\n", 0, m.start()) + 1
            bad.append(f"{f}:{line}: {fn} is called at every full cache reset; list it in CALLBACKS "
                       "with what it does then (drop and re-read, never an answer held for the "
                       "statement)")
        b = None
        for g in texts.values():
            b = body(g, fn)
            if b is not None:
                break
        if b is None or fn == "graph_catalog_relcache_callback":
            continue
        for flag in STATEMENT_FLAGS:
            if re.search(r"\b" + flag + r"\s*=", b):
                bad.append(f"{f}: {fn} sets {flag}, an answer held for the statement, from a "
                           "cache callback")
if found < 10:
    bad.append(f"found {found} cache callback registrations -- update this check")

P = "src/engine/storage/plexaridb.c"
t = texts.get(P, "")
cb = body(t, "graph_catalog_relcache_callback")
if cb is None or not re.search(r"if \(relid == InvalidOid\)\s*graph_catalog_reset = true;\s*"
                               r"else if \(relid == graph_catalog_relid\)\s*graph_catalog_stale = true;", cb):
    bad.append(f"{P}: graph_catalog_relcache_callback must test relid == InvalidOid first and set "
               "only graph_catalog_reset there, graph_catalog_stale for pdb_graphs alone")
ja = body(t, "junction_fastpath_answer")
if ja is None or not re.search(r"if \(graph_catalog_stale\)\s*return false;\s*"
                               r"if \(graph_catalog_reset\)\s*graph_catalog_revalidate\(\);\s*"
                               r"return fastpath_value && graph_catalog_revalidated && !graph_catalog_stale;", ja):
    bad.append(f"{P}: junction_fastpath_answer must answer no on a stale cache, re-read on a "
               "pending reset (graph_catalog_revalidate), and answer fastpath_value && "
               "graph_catalog_revalidated && !graph_catalog_stale")
jf = body(t, "junction_fastpath_catalog")
if jf is None or jf.count("return junction_fastpath_answer();") != 2 \
        or re.search(r"graph_catalog_reset\s*=", jf) or re.search(r"return fastpath_value;", jf):
    bad.append(f"{P}: junction_fastpath_catalog must answer through junction_fastpath_answer from "
               "the cache and after a fill, and its fill must leave a pending reset pending")
rf = body(t, "pdb_graph_catalog_refresh")
if rf is None or not re.search(r"bool\s+reset_pending = graph_catalog_reset;[\s\S]*"
                               r"pdb_graph_catalog_caches_reset\(\);\s*[\s\S]*?"
                               r"graph_catalog_reset = reset_pending;", rf):
    bad.append(f"{P}: pdb_graph_catalog_refresh must keep a pending reset across the caches it "
               "drops, for the fill's answer to re-read")
rv = body(t, "graph_catalog_revalidate")
if rv is None or not re.search(r"graph_catalog_reset = false;[\s\S]*ActiveSnapshotSet\(\) \|\| IsInParallelMode\(\)"
                               r"[\s\S]*RegisterSnapshot\(GetLatestSnapshot\(\)\)[\s\S]*"
                               r"graph_catalog_revalidated = graph_catalog_revalidated && alone;", rv) \
        or re.search(r"\bfastpath_value\s*=", rv):
    bad.append(f"{P}: graph_catalog_revalidate must clear the reset flag before it reads, read "
               "under the latest snapshot (guarded by ActiveSnapshotSet, refused in parallel "
               "mode), only narrow "
               "graph_catalog_revalidated, and never write fastpath_value")
cr = body(t, "pdb_graph_catalog_caches_reset")
if cr is None or "graph_catalog_reset = false;" not in cr or "graph_catalog_revalidated = true;" not in cr:
    bad.append(f"{P}: pdb_graph_catalog_caches_reset must clear the pending reset and the re-read")

if bad:
    print("check-reset-callbacks: a full cache reset is read as news of a cache:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-reset-callbacks: ok ({found} callback registrations, each listed)")
PY
