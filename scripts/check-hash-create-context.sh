#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-hash-create-context.sh -- every hash table names the memory it
# lives in, or is listed with its lifetime.
#
# THE CLASS
#
# hash_create() without HASH_CONTEXT puts the table under TopMemoryContext,
# which lives as long as the backend.  A table made for one call there is
# freed only by an explicit hash_destroy(): a path that skips it leaves a
# table behind on every call.  A table made for each planned statement and
# never destroyed grows a connection that runs many statements without
# bound.
#
# THE RULE
#
# Every hash_create() under src/ passes HASH_CONTEXT, so the table goes with
# the context it was made for, or its function is listed in HOLDERS:
#   session    -- a cache kept for the backend's life on purpose: created
#                 once, or replaced as a whole;
#   destroyed  -- a table its function hash_destroys before returning (the
#                 check asks that the function calls hash_destroy).
# A new context-less table is classified before it lands; a listed function
# that no longer makes one is removed from the list.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PYEOF'
import re
import subprocess
import sys

SESSION = "session"
DESTROYED = "destroyed"

HOLDERS = {
    "src/engine/algorithms/traversal/graph_traversal_filtered.c:pdb_bfs_filtered_pg": DESTROYED,
    "src/engine/algorithms/traversal/graph_traversal_filtered.c:pdb_dfs_filtered_pg": DESTROYED,
    "src/engine/csr/graph_store.c:rebuild_edge_type_hash": SESSION,
    "src/engine/csr/graph_store.c:graph_store_reclaim_orphaned_slots_among": DESTROYED,
    "src/engine/csr/graph_store.c:graph_store_bfs": DESTROYED,
    "src/engine/csr/graph_store.c:graph_store_all_shortest_paths_typed64": DESTROYED,
    "src/engine/csr/graph_store.c:graph_store_all_shortest_all_targets_typed64": DESTROYED,
    "src/engine/csr/graph_store.c:graph_store_build_pg": DESTROYED,
    "src/query/cypher/cypher_exec.c:scan_anchor_execute": SESSION,
    "src/query/cypher/cypher_exec_mutate.c:kept_text_plan": SESSION,
    "src/query/cypher/cypher_exec_traverse.c:csr_topo_plan": SESSION,
    "src/query/cypher/cypher_exec_traverse.c:exec_expand_inner": SESSION,
    "src/query/cypher/cypher_exec_traverse.c:var_expand_fetch_nodes": SESSION,
    "src/query/cypher/cypher_exec_traverse.c:exec_var_expand_input": DESTROYED,
}


def strip_c(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    t = re.sub(r"//[^\n]*", "", t)
    return re.sub(r'"(?:\\.|[^"\\\n])*"', '""', t)


def functions(t):
    out = []
    for m in re.finditer(r"^(?=[A-Za-z_])(?:static\s+)?(?:inline\s+)?[\w\s\*]+?\b(\w+)\s*\([^;{]*\)\s*\{",
                         t, re.M):
        if m.group(1) in ("if", "for", "while", "switch", "return", "sizeof"):
            continue
        i, d = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                d += 1
            elif t[j] == "}":
                d -= 1
                if d == 0:
                    out.append((i, j, m.group(1)))
                    break
    return out


CALL = re.compile(r"(?<![A-Za-z0-9_])hash_create\s*\(")
files = [p for p in subprocess.run(["git", "ls-files", "src"], capture_output=True,
                                   text=True, check=True).stdout.split() if p.endswith(".c")]
bad = []
seen = set()
for p in files:
    t = strip_c(open(p, encoding="utf-8", errors="replace").read())
    spans = None
    for m in CALL.finditer(t):
        i, d = m.end(), 1
        while d and i < len(t):
            d += (t[i] == "(") - (t[i] == ")")
            i += 1
        if "HASH_CONTEXT" in t[m.start():i]:
            continue
        if spans is None:
            spans = functions(t)
        line = t.count("\n", 0, m.start()) + 1
        fn = [(a, b, n) for a, b, n in spans if a <= m.start() <= b]
        if not fn:
            bad.append(f"{p}:{line}: hash_create outside a function it can name")
            continue
        a, b, name = fn[0]
        key = f"{p}:{name}"
        seen.add(key)
        cls = HOLDERS.get(key)
        if cls is None:
            bad.append(f"{p}:{line}: hash_create in {name} names no HASH_CONTEXT, so the table "
                       f"lives in TopMemoryContext; pass the context it belongs to, or list "
                       f"{key} in HOLDERS as session or destroyed")
        elif cls == DESTROYED and not re.search(r"\bhash_destroy\s*\(", t[a:b]):
            bad.append(f"{p}:{line}: {name} is listed as destroying its table, and calls no "
                       f"hash_destroy")
for key in sorted(set(HOLDERS) - seen):
    bad.append(f"{key}: listed in HOLDERS, and makes no context-less table now: remove it")

if bad:
    print("check-hash-create-context: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-hash-create-context: ok ({len(seen)} listed functions make context-less tables)")
PYEOF
