#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-loop-interrupts.sh -- every loop whose work grows with the graph
# reaches CHECK_FOR_INTERRUPTS at a bounded interval.
#
# THE CLASS
#
# statement_timeout and pg_cancel_backend only set a flag; the backend acts
# on it at its next CHECK_FOR_INTERRUPTS.  An algorithm that checks once
# per outer iteration, where one iteration passes over every pair of nodes
# (as pdb_graph_partition and pdb_graph_partition_cut's Kernighan-Lin,
# pdb_core_periphery_quality and pdb_node_vulnerability do), can run for
# minutes on a few thousand nodes without a check: a call any role can
# make then holds a backend, and a core, until the server restarts.
#
# THE RULE
#
# In src/engine/algorithms, storage, sampling, generators and transforms,
# a loop whose body holds another loop -- written there, or in a function
# of the same file it calls -- reaches CHECK_FOR_INTERRUPTS() in its body
# (at its own level or deeper) or in a same-file function its body calls.
# The innermost loop of a nest then runs at most once between two checks.
# A nest proven bounded (its outer loop over a constant or a small fixed
# set) is listed in BOUNDED with the reason; an entry the sources no longer
# produce fails the check.
#
# An OpenMP region (the statement after #pragma omp parallel, for, task,
# taskloop, sections or simd) runs on worker threads, where an interrupt
# must not be processed: ProcessInterrupts raises an error, and an error
# raised off the backend's own thread crashes it.  No CHECK_FOR_INTERRUPTS
# may stand in a region, or in a same-file function a region calls; a loop
# in a region is not asked for one -- the serial loop around the region
# checks between its passes.
#
# KNOWN LIMITS: a region runs to its end once started; a loop is read from
# the text (for, while, do), its body to its matching brace or, unbraced,
# to its statement's semicolon; a call through a pointer or into another
# file is not followed (an SPI query checks for interrupts inside the
# executor, so a loop of queries is not a finding); src/engine/csr, tam
# and wal are the storage engine's own and are not covered here.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
DIRS = ["src/engine/algorithms", "src/engine/storage", "src/engine/sampling",
        "src/engine/generators", "src/engine/transforms"]

# path:function:line-of-loop-header-text -> reason.  Keyed by the loop's
# header text (whitespace folded), not its line, so an unrelated edit
# above it does not stale the entry.
BOUNDED = {
}

CFI = re.compile(r"\bCHECK_FOR_INTERRUPTS\s*\(")
OMP = re.compile(r"^[ \t]*#[ \t]*pragma[ \t]+omp[ \t]+(?:parallel|for|task|taskloop|sections|simd)\b",
                 re.M)
LOOP = re.compile(r"\b(for|while)\s*\(|\bdo\s*\{")


def strip(src):
    out, i, n = list(src), 0, len(src)
    while i < n:
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif src[i] in "\"'":
            q, j = src[i], i + 1
            while j < n and src[j] != q:
                j += 2 if src[j] == "\\" else 1
            for k in range(i + 1, min(j, n)):
                if out[k] != "\n":
                    out[k] = " "
            i = j + 1
        elif src[i] == "#" and src[src.rfind("\n", 0, i) + 1:i].strip() == "":
            # A preprocessor line, indented or not, and its continuations
            # is not code here.
            j = i
            while True:
                e = src.find("\n", j)
                if e < 0:
                    e = n
                    break
                if src[e - 1] != "\\":
                    break
                j = e + 1
            for k in range(i, e):
                out[k] = " "
            i = e
        else:
            i += 1
    return "".join(out)


def match(t, i, open_, close):
    depth = 0
    for j in range(i, len(t)):
        if t[j] == open_:
            depth += 1
        elif t[j] == close:
            depth -= 1
            if depth == 0:
                return j + 1
    return len(t)


def statement_end(t, i):
    """From i, the end of one statement: a braced block, or up to the
    semicolon at depth 0 (a nested unbraced loop included)."""
    j = i
    while j < len(t) and t[j].isspace():
        j += 1
    if j < len(t) and t[j] == "{":
        return match(t, j, "{", "}")
    m = re.match(r"(for|while)\s*\(", t[j:])
    if m:
        h = match(t, j + m.end() - 1, "(", ")")
        return statement_end(t, h)
    m = re.match(r"if\s*\(", t[j:])
    if m:
        h = match(t, j + m.end() - 1, "(", ")")
        e = statement_end(t, h)
        k = e
        while k < len(t) and t[k].isspace():
            k += 1
        if t.startswith("else", k) and not re.match(r"\w", t[k + 4:k + 5]):
            return statement_end(t, k + 4)
        return e
    depth = 0
    while j < len(t):
        c = t[j]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == ";" and depth <= 0:
            return j + 1
        j += 1
    return len(t)


FUNC = re.compile(r"^[A-Za-z_][\w\s\*]*?\b(\w+)\s*\(([^;{}]*)\)\s*\{", re.M)


def functions(t):
    for m in FUNC.finditer(t):
        lo = m.end() - 1
        # The name is the identifier before the parameter list: the last
        # parenthesised group before the body (an __attribute__((...))
        # ahead of it is not the name).
        j = lo - 1
        while j > m.start() and t[j].isspace():
            j -= 1
        depth = 0
        while j > m.start():
            if t[j] == ")":
                depth += 1
            elif t[j] == "(":
                depth -= 1
                if depth == 0:
                    break
            j -= 1
        nm = re.search(r"(\w+)\s*$", t[m.start():j])
        name = nm.group(1) if nm else m.group(1)
        if name in ("if", "while", "for", "switch", "return", "sizeof"):
            continue
        yield name, lo, match(t, lo, "{", "}")


def loops(t, lo, hi):
    """(header start, header text, body start, body end) of every loop."""
    out = []
    for m in LOOP.finditer(t, lo, hi):
        if m.group(1):
            h = match(t, m.end() - 1, "(", ")")
            # `while (...);` closing a do-loop is not a loop of its own.
            k = h
            while k < hi and t[k].isspace():
                k += 1
            if m.group(1) == "while" and k < hi and t[k] == ";":
                continue
            b0 = h
            b1 = statement_end(t, h)
            header = re.sub(r"\s+", " ", t[m.start():h])
        else:
            b0 = m.end() - 1
            b1 = match(t, b0, "{", "}")
            header = "do"
        out.append((m.start(), header, b0, b1))
    return out


bad, seen = [], set()
for d in DIRS:
    for path in sorted(glob.glob(os.path.join(root, d, "**", "*.c"), recursive=True)):
        raw = open(path, errors="replace").read()
        t = strip(raw)
        rel = os.path.relpath(path, root)
        # OpenMP regions: the statement after the pragma (and its
        # continuation lines), on the stripped text, whose offsets match.
        regions = []
        for m in OMP.finditer(raw):
            e = m.start()
            while True:
                nl = raw.find("\n", e)
                if nl < 0 or raw[nl - 1] != "\\":
                    break
                e = nl + 1
            nl = raw.find("\n", e)
            if nl < 0:
                continue
            regions.append((nl + 1, statement_end(t, nl + 1)))
        in_region = lambda pos: any(a <= pos < b for a, b in regions)
        funcs = list(functions(t))
        has_loop = {}
        has_cfi = {}
        for name, lo, hi in funcs:
            has_loop[name] = LOOP.search(t, lo, hi) is not None
            has_cfi[name] = CFI.search(t, lo, hi) is not None
        # A function reaches a check if it, or a same-file function it
        # calls, does (to a fixpoint).
        calls = {}
        for name, lo, hi in funcs:
            calls[name] = {c for c in re.findall(r"\b(\w+)\s*\(", t[lo:hi])
                           if c in has_loop and c != name}
        reaches = dict(has_cfi)
        loops_in = dict(has_loop)
        changed = True
        while changed:
            changed = False
            for name in calls:
                for c in calls[name]:
                    if reaches.get(c) and not reaches[name]:
                        reaches[name] = True
                        changed = True
                    if loops_in.get(c) and not loops_in[name]:
                        loops_in[name] = True
                        changed = True
        for a, b in regions:
            fn = next((n for n, lo, hi in funcs if lo <= a < hi), "?")
            line = t.count("\n", 0, a) + 1
            if CFI.search(t, a, b):
                bad.append(f"  {rel}:{t.count(chr(10), 0, CFI.search(t, a, b).start()) + 1}: "
                           f"{fn}: CHECK_FOR_INTERRUPTS in an OpenMP region (line {line})")
            for c in {c for c in re.findall(r"\b(\w+)\s*\(", t[a:b]) if c in has_loop}:
                if has_cfi.get(c) or reaches.get(c):
                    bad.append(f"  {rel}:{line}: {fn}: an OpenMP region calls {c}, which "
                               "checks for interrupts")
        for name, lo, hi in funcs:
            for start, header, b0, b1 in loops(t, lo, hi):
                if in_region(start):
                    continue
                body = t[b0:b1]
                callees = {c for c in re.findall(r"\b(\w+)\s*\(", body) if c in has_loop}
                nested = LOOP.search(body) is not None or any(loops_in[c] for c in callees)
                if not nested:
                    continue
                if CFI.search(body) or any(reaches[c] for c in callees):
                    continue
                key = f"{rel}:{name}:{header}"
                if key in BOUNDED:
                    seen.add(key)
                    continue
                line = t.count("\n", 0, start) + 1
                bad.append(f"  {rel}:{line}: {name}: {header}")

stale = sorted(k for k in BOUNDED if k not in seen)
if bad or stale:
    if bad:
        print("check-loop-interrupts: a loop over a loop that never checks for interrupts:")
        print("\n".join(bad))
        print("Call CHECK_FOR_INTERRUPTS() in the loop's body, or list the nest in")
        print("BOUNDED with the reason it is bounded.")
    if stale:
        print("check-loop-interrupts: BOUNDED entries the sources no longer produce:")
        print("\n".join("  " + k for k in stale))
    print(f"check-loop-interrupts: {len(bad)} finding(s), {len(stale)} stale")
    sys.exit(1)
print(f"check-loop-interrupts: every nested loop reaches CHECK_FOR_INTERRUPTS "
      f"({len(BOUNDED)} bounded nests listed)")
PY
