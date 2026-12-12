#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-omp-cancel.sh -- a parallel loop can be cancelled.
#
# THE CLASS
#
# An OpenMP loop's workers never call CHECK_FOR_INTERRUPTS (PostgreSQL's
# interrupt handling runs on the main thread), so a cancel, a statement
# timeout or a terminate waits for the whole loop.  For superlinear work --
# a breadth-first search from every source, a triangle intersection -- that is minutes on a
# large graph that no one can stop, and a role that may call it holds a
# backend and its cores for as long as it likes.
#
# THE RULE
#
# Every function with a `#pragma omp parallel` region calls
# pdb_omp_cancel_seen() (workers take no more work once a cancel is
# pending; pdb_omp_cancel_end() raises it after the loop), or is listed
# below with why it need not: each of its parallel regions is one linear
# pass, and the function polls between passes or runs only as a build.
#
# A second class, checked below the first: a worker thread that cannot
# allocate its scratch memory (malloc, since PostgreSQL's allocator is not
# thread-safe) cannot raise an error either, so it skips its share of the
# work.  Skipped silently, the loop returns partial results -- a
# centrality score missing some sources' contributions -- as if they were
# whole.  So a branch inside a parallel loop that tests a pointer the loop
# allocated for NULL and skips (continue, break or return) must set a
# failure flag (a variable whose name holds "fail", assigned true or 1, or
# stored with __atomic_store_n), which the main thread turns into an error
# after the loop.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import re, subprocess, sys

LINEAR = {
    "src/engine/algorithms/community/leiden.c:leiden_local_move_phase":
        "each region is one visit per node; the passes poll between them",
    "src/engine/csr/graph_store.c:graph_store_build_pg":
        "the store build: linear passes over its entries",
    "src/engine/csr/projection_store.c:projection_sort_runs":
        "one sort of each node's run of neighbours",
    "src/engine/csr/projection_store.c:projection_store_build":
        "the projection build: linear passes over its relationships",
    "src/engine/storage/graph_projection.c:pagerank_kernel":
        "each region is one pass over the CSR; the iterations poll between them",
    "src/engine/storage/graph_projection.c:tri_forward_build":
        "builds the forward lists in linear passes; it polls between them",
}

files = subprocess.run(["git", "ls-files", "src/*.c", "enterprise/*.c"],
                       capture_output=True, text=True, check=True).stdout.split()
bad = []
seen = set()
for f in files:
    text = open(f, encoding="utf-8", errors="replace").read()
    if "omp parallel" not in text:
        continue
    starts = [(m.start(), m.group(1)) for m in
              re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", text, re.M | re.S)
              if m.group(1) not in ("if", "for", "while", "switch")]
    for p in re.finditer(r"#\s*pragma\s+omp\s+parallel", text):
        fn = None
        for pos, name in starts:
            if pos < p.start():
                fn = (pos, name)
        if fn is None:
            continue
        key = f"{f}:{fn[1]}"
        if key in seen:
            continue
        seen.add(key)
        # the function's body: from its brace to the next function start
        nxt = min([pos for pos, _ in starts if pos > fn[0]] + [len(text)])
        body = text[fn[0]:nxt]
        if "pdb_omp_cancel_seen()" in body and "pdb_omp_cancel_end()" in body:
            continue
        if key in LINEAR:
            continue
        line = text.count("\n", 0, p.start()) + 1
        bad.append(f"{f}:{line}: {fn[1]} runs a parallel loop that never polls for a cancel")

stale = [k for k in LINEAR if k not in seen]
if stale:
    bad += [f"{k}: listed as linear but has no parallel region" for k in stale]
if bad:
    print("check-omp-cancel: FAIL -- poll with pdb_omp_cancel_seen()/pdb_omp_cancel_end() (see the header):")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-omp-cancel: OK ({len(seen)} functions with parallel regions)")
PY

python3 - <<'PY'
import re, subprocess, sys

def strip_comments(t):
    t = re.sub(r'/\*.*?\*/', lambda m: re.sub(r'[^\n]', ' ', m.group(0)), t, flags=re.S)
    return re.sub(r'//[^\n]*', lambda m: ' ' * len(m.group(0)), t)

def block_end(t, i):
    """From an opening brace at i, the offset after its matching close."""
    d = 0
    while i < len(t):
        if t[i] == '{': d += 1
        elif t[i] == '}':
            d -= 1
            if d == 0: return i + 1
        i += 1
    return len(t)

def paren_end(t, i):
    d = 0
    while i < len(t):
        if t[i] == '(': d += 1
        elif t[i] == ')':
            d -= 1
            if d == 0: return i + 1
        i += 1
    return len(t)

ALLOC = re.compile(r'\b(\w+)\s*=(?!=)[^;]*?\b(?:malloc|calloc|realloc|aligned_alloc)\s*\(')
FLAG = re.compile(r'\b\w*fail\w*\s*=\s*(true|1)\b|__atomic_store_n\s*\(\s*&\s*\w*fail\w*\s*,\s*(true|1)\b')
files = subprocess.run(['git', 'ls-files', 'src/*.c', 'enterprise/*.c'], capture_output=True, text=True, check=True).stdout.split()
bad = []
for f in files:
    raw = open(f, encoding='utf-8', errors='replace').read()
    if 'omp parallel' not in raw: continue
    t = strip_comments(raw)
    for p in re.finditer(r'#\s*pragma\s+omp\s+parallel[^\n]*\n', t):
        i = p.end()
        # skip preprocessor lines between the pragma and its statement
        while True:
            m = re.match(r'[ \t]*#[^\n]*\n', t[i:])
            if not m: break
            i += m.end()
        m = re.match(r'\s*for\s*\(', t[i:])
        if m:
            i = paren_end(t, i + m.end() - 1)
        j = t.find('{', i)
        if j < 0 or t[i:j].strip(): continue   # a single-statement loop body holds no branch
        body_start, body_end = j, block_end(t, j)
        body = t[body_start:body_end]
        names = set(ALLOC.findall(body))
        if not names: continue
        for c in re.finditer(r'\bif\s*\(', body):
            ce = paren_end(body, c.end() - 1)
            cond = body[c.end():ce - 1]
            if not any(re.search(r'!\s*' + n + r'\b|\b' + n + r'\s*==\s*NULL|NULL\s*==\s*' + n + r'\b', cond) for n in names):
                continue
            k = ce
            while body[k].isspace(): k += 1
            branch = body[k:block_end(body, k)] if body[k] == '{' else body[k:body.find(';', k) + 1]
            if 'continue' not in branch and 'break' not in branch and 'return' not in branch:
                continue          # not a skip: e.g. a guard around a free
            if FLAG.search(branch): continue
            line = raw.count('\n', 0, body_start + c.start()) + 1
            shown = re.sub(r'\s+', ' ', cond).strip()[:70]
            bad.append(f'{f}:{line}: if ({shown}) skips without a failure flag')
if bad:
    print("check-omp-cancel: FAIL -- a parallel loop skips work on a failed allocation without a failure flag:")
    print("\n".join(bad))
    print("  Set a shared flag (scratch_failed = true, or __atomic_store_n(&failed, 1, ...)) in the\n"
          "  branch and raise an error after the loop: a skipped share leaves the results partial.")
    sys.exit(1)
print("check-omp-cancel: OK (every failed allocation in a parallel loop sets a failure flag)")
PY
