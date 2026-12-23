#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-subquery-lifetimes.sh -- nothing a statement keeps points into what
# a nested statement gives back.
#
# THE CLASS
#
# A Cypher statement can run another while it runs: a COLLECT, EXISTS or
# COUNT subquery body is planned and executed again for each outer row, in
# a memory context deleted after the row; SQL text inlined into a
# statement may call pdb_cypher.  The outer statement goes on afterwards
# with whatever pointers it held.  Three of them pointed at what the inner
# one had freed or started over: the planner's one variable table, used in
# place by a plan the cache did not keep; a row-invariant operand's value,
# remembered on the body's syntax tree under an enclosing Filter's scan
# generation; and a kept multi-hop plan, pushed out of its cache by the
# inner statement's plan while the executor was still running it.
#
# THE RULE
#
#  1. No file of src/query but the planner calls cypher_plan_get_vars():
#     whatever runs a plan takes its own copy with cypher_plan_take_vars().
#  2. In cypher_expr.c every cypher_exec_plan() call, each the run of a
#     subquery body, has ctx->filter_scan_gen set to 0 just before it and
#     set back just after.  An error caught further out leaves it 0, which
#     memoises nothing; the generation is never rewound to an older one
#     (check-exec-restore.sh).
#  3. In cypher_exec_traverse.c a plan of the multi-hop cache or of the
#     Expand plan cache is executed only by that cache's execute function,
#     which counts the entry in use inside PG_TRY and gives the count back
#     in PG_FINALLY; an eviction skips an entry in use, a replacement
#     declines one, and clearing the Expand cache keeps one.  The Expand
#     cache's plans read the graph tables, whose row policies may call
#     functions that run Cypher.
#
# Pass a repository root to check another tree (check-rule-teeth.sh does,
# on a mutated copy).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, sys

root = sys.argv[1]
bad = []


def read(rel):
    return open(os.path.join(root, rel), encoding="utf-8", errors="replace").read()


def code(text):
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)


def func(text, name):
    m = re.search(r"^" + re.escape(name) + r"\(", text, re.M)
    if not m:
        return ""
    i = text.find("{", m.end())
    depth, j = 0, i
    while j < len(text):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i:j + 1]
        j += 1
    return ""


import glob
for path in sorted(glob.glob(os.path.join(root, "src/query/**/*.c"), recursive=True)):
    rel = os.path.relpath(path, root)
    if rel.endswith("cypher_planner.c"):
        continue
    q = code(read(rel))
    for m in re.finditer(r"cypher_plan_get_vars\s*\(\s*\)", q):
        line = q.count("\n", 0, m.start()) + 1
        bad.append(f"{rel}:{line}: code outside the planner uses the planner's own "
                   "variable table: take a copy with cypher_plan_take_vars()")

e = code(read("src/query/cypher/cypher_expr.c"))
runs = 0
for m in re.finditer(r"cypher_exec_plan\s*\(", e):
    runs += 1
    line = e.count("\n", 0, m.start()) + 1
    prior = e[:e.rfind("\n", 0, m.start())].rstrip().splitlines()
    before = prior[-1].strip() if prior else ""
    stmt_end = e.find(";", m.start())
    after = e[stmt_end + 1:].lstrip().splitlines()[0].strip()
    if before != "ctx->filter_scan_gen = 0;" or after != "ctx->filter_scan_gen = saved_gen;":
        bad.append(f"src/query/cypher/cypher_expr.c:{line}: a subquery body runs under the enclosing "
                   "Filter's scan generation: set ctx->filter_scan_gen to 0 on the line before the "
                   "call and back to saved_gen on the line after")
if runs == 0:
    bad.append("src/query/cypher/cypher_expr.c: no cypher_exec_plan() call found: this rule reads nothing")

T = "src/query/cypher/cypher_exec_traverse.c"
t = code(read(T))
HELD = r"entry->in_use\+\+;\s*PG_TRY\(\);.*SPI_execute_plan\(entry->plan.*PG_FINALLY\(\);\s*\{\s*entry->in_use--;"
for cache, execute, evict, get, skip in (
        ("multi-hop", "multihop_plan_cache_execute", "multihop_plan_cache_evict_lru",
         "multihop_plan_cache_get", r"e->in_use == 0"),
        ("Expand", "expand_plan_cache_execute", "expand_plan_cache_evict_lru",
         "expand_plan_cache_lookup_or_build", r"entry->in_use == 0")):
    if not re.search(HELD, func(t, execute), re.S):
        bad.append(f"{T}: {execute} does not hold the entry in use for the execution and give it "
                   "back when the execution raises")
    if not re.search(skip, func(t, evict)):
        bad.append(f"{T}: {evict} may evict a plan that is being executed")
    if not re.search(r"if \(entry->in_use > 0\)\s*(\{\s*pfree\(names_key\);\s*)?return NULL;",
                     func(t, get)):
        bad.append(f"{T}: {get} may replace a plan that is being executed")
if not re.search(r"if \(entry->in_use > 0\)\s*held = true;.*if \(!held\)\s*\{\s*hash_destroy",
                 func(t, "expand_plan_cache_clear_internal"), re.S):
    bad.append(f"{T}: expand_plan_cache_clear_internal may free a plan that is being executed")
# A cache entry's plan is executed only through the two helpers.  The
# function an execution is in is the last name at the start of a line
# before it.
for m in re.finditer(r"SPI_execute_plan\(\s*(?:cache_)?entry->plan", t):
    names = re.findall(r"^(\w+)\(", t[:m.start()], re.M)
    inside = names[-1] if names else "?"
    if inside in ("multihop_plan_cache_execute", "expand_plan_cache_execute"):
        continue
    if re.search(r"multihop_plan_cache_get\(|expand_plan_cache_lookup_or_build\(", func(t, inside)):
        line = t.count("\n", 0, m.start()) + 1
        bad.append(f"{T}:{line}: a plan cache entry's plan is executed directly in {inside}: call "
                   "multihop_plan_cache_execute() or expand_plan_cache_execute()")
if bad:
    print("check-subquery-lifetimes: a statement keeps a pointer a nested statement may free:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-subquery-lifetimes: OK ({runs} subquery body runs clear the scan generation; "
      "only the planner reads its own variable table; both plan caches hold plans in use)")
PY
