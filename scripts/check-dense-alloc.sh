#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-dense-alloc.sh -- an n-by-n matrix is sized by pdb_dense_alloc.
#
# THE CLASS
#
# An algorithm that holds an n-by-n matrix over the graph's nodes and sizes
# it as n * n * sizeof(element) with n an int overflows: the product of two
# ints wraps, at 65,536 nodes to 0 and a little above it to a small
# positive number.  The allocation then succeeds with a short chunk, and
# the algorithm's writes run past its end, corrupting the backend's memory.
#
# THE RULE
#
# A size computed as a product in which one count appears twice beside a
# sizeof -- n * n * sizeof(T), sizeof(T) * n * n, n * sizeof(T) * n, with
# or without casts -- is refused anywhere in the C sources outside
# src/include/pdb_dense.h.  pdb_dense_alloc() allocates such a matrix and
# pdb_dense_bytes() gives its size for a memset or memcpy; both compute in
# Size and raise a limit error naming the algorithm and the node count.
# A size that is only compared with a threshold, computed in a 64-bit type,
# is listed in ESTIMATES with why.  The baseline is zero.
#
# A SECOND SHAPE OF THE SAME CLASS
#
# A table indexed by a value the caller chose -- a cluster label, a community
# id -- and sized by the spread of those values, (max - min + 1) * sizeof(T),
# is short or enormous whenever the values are far apart or negative: the
# difference of two ints wraps too.  Such a size is refused as well.
# pdb_dense_ranks() gives each value its rank among the distinct ones, and
# the table is then sized and indexed by the count of distinct values.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import re, subprocess, sys

HELPER = "src/include/pdb_dense.h"

# A size that is only compared, never allocated, computed in a 64-bit type,
# keyed by file and the variable it is assigned to.
ESTIMATES = {
    ("src/engine/storage/graph_analytics.c", "cache_memory"):
        "the adjacency cache's size, compared with a threshold to choose the algorithm",
}


def mask(text):
    """The text with comments and string literals blanked, offsets kept."""
    out = list(text)
    i, n = 0, len(text)

    def blank(a, b):
        for k in range(a, min(b, n)):
            if out[k] != '\n':
                out[k] = ' '

    while i < n:
        if text.startswith('/*', i):
            j = text.find('*/', i + 2)
            j = n if j < 0 else j + 2
            blank(i, j)
            i = j
        elif text.startswith('//', i):
            j = text.find('\n', i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif text[i] in '"\'':
            q, j = text[i], i + 1
            while j < n and text[j] != q and text[j] != '\n':
                j += 2 if text[j] == '\\' else 1
            blank(i + 1, j)
            i = j + 1
        else:
            i += 1
    return ''.join(out)


CAST = r'(?:\(\s*(?:Size|size_t|uint64|int64|uint32|int32|int|long|unsigned(?:\s+long)?)\s*\)\s*)*'
OPERAND = r'(?:[A-Za-z_][\w]*(?:\s*(?:->|\.)\s*[A-Za-z_]\w*)*|\(\s*[A-Za-z_][\w]*(?:\s*(?:->|\.)\s*[A-Za-z_]\w*)*\s*\))'
LEFT = re.compile(r'(' + CAST + OPERAND + r')\s*\*\s*$')
RIGHT = re.compile(r'^\s*\*\s*(' + CAST + OPERAND + r')')
SIZEOF = re.compile(r'\bsizeof\s*\(')


def balanced_end(text, i):
    depth = 0
    while i < len(text):
        if text[i] == '(':
            depth += 1
        elif text[i] == ')':
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return len(text)


def name_of(factor):
    f = re.sub(CAST, '', factor.strip())
    f = re.sub(r'\s+', '', f).strip('()')
    if re.fullmatch(r'[A-Z][A-Z0-9_]*', f):
        return None                 # a constant, not a count
    return f


files = subprocess.run(['git', 'ls-files', 'src/*.c', 'src/*.h', 'enterprise/*.c', 'enterprise/*.h'],
                       capture_output=True, text=True, check=True).stdout.split()
bad = []
for rel in files:
    if rel == HELPER:
        continue
    text = open(rel, encoding='utf-8', errors='replace').read()
    m = mask(text)
    for s in SIZEOF.finditer(m):
        start, end = s.start(), balanced_end(m, s.end() - 1)
        factors = []
        left = m[max(0, start - 400):start]
        while True:
            lm = LEFT.search(left)
            if not lm:
                break
            factors.append(lm.group(1))
            left = left[:lm.start()]
        right = m[end:end + 400]
        while True:
            rm = RIGHT.match(right)
            if not rm:
                break
            factors.append(rm.group(1))
            right = right[rm.end():]
        names = [x for x in (name_of(f) for f in factors) if x]
        twice = sorted({x for x in names if names.count(x) > 1})
        if twice:
            stmt = m[max(m.rfind(c, 0, start) for c in ';{}') + 1:start]
            assigned = re.match(r'\s*([A-Za-z_]\w*)\s*=', stmt)
            if assigned and (rel, assigned.group(1)) in ESTIMATES:
                continue
            line = text.count('\n', 0, start) + 1
            shown = re.sub(r'\s+', ' ', text[text.rfind('\n', 0, start) + 1:text.find('\n', end)]).strip()
            bad.append(f'{rel}:{line}: {shown[:110]}  (count {twice[0]} squared)')
SPREAD = re.compile(r'\(\s*\w*max\w*\s*-\s*\w*min\w*\s*(?:\+\s*1\s*)?\)\s*\*\s*(?:\(\s*Size\s*\)\s*)?sizeof'
                    r'|sizeof\s*\([^()]*\)\s*\*\s*\(\s*\w*max\w*\s*-\s*\w*min\w*')
spread = []
for rel in files:
    if rel == HELPER:
        continue
    text = open(rel, encoding='utf-8', errors='replace').read()
    m = mask(text)
    for s in SPREAD.finditer(m):
        line = text.count('\n', 0, s.start()) + 1
        shown = re.sub(r'\s+', ' ', text[text.rfind('\n', 0, s.start()) + 1:text.find('\n', s.end())]).strip()
        spread.append(f'{rel}:{line}: {shown[:110]}')
if spread:
    print('check-dense-alloc: FAIL -- a table sized by the spread of its index values:', file=sys.stderr)
    for b in spread:
        print('  ' + b, file=sys.stderr)
    print('  Index by rank: pdb_dense_ranks(values, n, ranks) answers the count of distinct\n'
          '  values, which sizes the table, and each value\'s rank, which indexes it.', file=sys.stderr)
    sys.exit(1)
if bad:
    print('check-dense-alloc: FAIL -- an n-by-n size computed outside pdb_dense.h:', file=sys.stderr)
    for b in bad:
        print('  ' + b, file=sys.stderr)
    print('  Use pdb_dense_alloc(ctx, n, sizeof(T), zero, "<algorithm>") for the matrix and\n'
          '  pdb_dense_bytes(n, sizeof(T), "<algorithm>") for its size: an int n * n wraps at\n'
          '  65,536 nodes and the allocation comes back short.', file=sys.stderr)
    sys.exit(1)
print('check-dense-alloc: OK (every n-by-n size goes through pdb_dense.h; no table sized by a spread of values)')
PY
