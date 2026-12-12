#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-store-huge-alloc.sh — per-node arrays in the graph store's CSR
# (compressed sparse row) readers must be HUGE allocations, never plain
# palloc/palloc0.
#
# WHY THIS EXISTS
#
# PostgreSQL's palloc refuses requests over MaxAllocSize (1 GB): that is
# 134M int64 slots or 268M int32 slots. The store's readers size their
# breadth-first search frontiers, degree arrays and score vectors by the
# store's node count, and a graph can hold more nodes than that.  Such an
# allocation fails with
#     invalid memory alloc request size <n>
# only on a graph past the cap, after the build has succeeded, so tests
# on smaller graphs never meet it.
#
# The door is palloc_extended(size, MCXT_ALLOC_HUGE) (or
# MemoryContextAllocExtended, repalloc_huge, pdb_spi_palloc_huge); this check
# fails the gate on a plain allocation in src/engine/ that multiplies one
# count.  It reads the shape, not a list of names, so an array in another
# directory or sized by a count of another name (csr_node_count, for
# example) is still caught.
#
# The limit is also a guard.  An allocation that multiplies two counts, an
# n * n matrix, is refused past about 32,000 nodes before its work starts, and
# nothing else refuses it: a huge one would run the host out of memory.  So
# this check fails the other way round too, on a huge allocation of a product
# of counts.  A count its function set to a product is a product.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PYEOF'
import re
import subprocess
import sys


CALLS = ('palloc', 'palloc0', 'repalloc', 'MemoryContextAlloc', 'MemoryContextAllocZero', 'SPI_palloc',
         'palloc_extended', 'repalloc_huge', 'MemoryContextAllocHuge', 'MemoryContextAllocExtended',
         'pdb_spi_palloc_huge')
SIZE_ARG = {'palloc': 0, 'palloc0': 0, 'SPI_palloc': 0, 'palloc_extended': 0, 'pdb_spi_palloc_huge': 0,
            'repalloc': 1, 'repalloc_huge': 1, 'MemoryContextAlloc': 1, 'MemoryContextAllocZero': 1,
            'MemoryContextAllocHuge': 1, 'MemoryContextAllocExtended': 1}
CALL = re.compile(r'(?<![A-Za-z0-9_])(' + '|'.join(CALLS) + r')\s*\(')


def mask(text):
    """The text with comments, strings and preprocessor lines blanked, offsets kept."""
    out = list(text)
    i, n = 0, len(text)
    line_start = True
    while i < n:
        c = text[i]
        if c == '\n':
            line_start = True
            i += 1
            continue
        if line_start and c in ' \t':
            i += 1
            continue
        if line_start and c == '#':
            while i < n and text[i] != '\n':
                if text[i] == '\\' and i + 1 < n and text[i + 1] == '\n':
                    out[i] = ' '
                    i += 2
                    continue
                out[i] = ' '
                i += 1
            continue
        line_start = False
        if text.startswith('/*', i):
            j = text.find('*/', i + 2)
            j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != '\n':
                    out[k] = ' '
            i = j
        elif text.startswith('//', i):
            while i < n and text[i] != '\n':
                out[i] = ' '
                i += 1
        elif c in '"\'':
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == '\\' else 1
            for k in range(i + 1, min(j, n)):
                if out[k] != '\n':
                    out[k] = ' '
            i = j + 1
        else:
            i += 1
    return ''.join(out)


def split_args(masked, start):
    """From just inside a call's '(': the argument spans and the closing offset."""
    depth, i = 0, start
    begin = start
    spans = []
    while i < len(masked):
        c = masked[i]
        if c in '([{':
            depth += 1
        elif c in ')]}':
            if depth == 0:
                spans.append((begin, i))
                return spans, i
            depth -= 1
        elif c == ',' and depth == 0:
            spans.append((begin, i))
            begin = i + 1
        i += 1
    return None, None


def top_split(expr, seps):
    parts, depth, cur = [], 0, ''
    for c in expr:
        if c in '([{':
            depth += 1
        elif c in ')]}':
            depth -= 1
        if depth == 0 and c in seps:
            parts.append(cur)
            cur = ''
        else:
            cur += c
    parts.append(cur)
    return parts


CAST = re.compile(r'^\(\s*(?:Size|size_t|uint64|int64|long|unsigned long)\s*\)')


def strip(e):
    e = e.strip()
    while True:
        m = CAST.match(e)
        if m:
            e = e[m.end():].strip()
            continue
        if e.startswith('(') and e.endswith(')'):
            depth = 0
            for i, c in enumerate(e):
                depth += c == '('
                depth -= c == ')'
                if depth == 0 and i < len(e) - 1:
                    return e
            e = e[1:-1].strip()
            continue
        return e


def constant(e):
    """True when a factor names no value that grows with the data."""
    e = re.sub(r'sizeof\s*\([^()]*(\([^()]*\)[^()]*)*\)', '1', e)
    e = re.sub(r'offsetof\s*\([^()]*\)', '1', e)
    names = re.findall(r'[A-Za-z_][A-Za-z0-9_]*', e)
    return all(n.isupper() or re.fullmatch(r'[A-Z][A-Z0-9_]*', n) for n in names if n != 'Max' and n != 'Min')


def factors(e):
    """The non-constant factors of a size expression."""
    e = strip(e)
    tops = [p for p in top_split(e, '+-') if p.strip()]
    if len(tops) > 1:
        # A sum: its largest term decides, and a term with sizeof is that term.
        sized = [t for t in tops if 'sizeof' in t]
        if not sized:
            return [e] if not constant(e) else []
        best = []
        for t in sized:
            f = factors(t)
            if len(f) > len(best):
                best = f
        return best
    out = []
    for p in top_split(e, '*/'):
        p = strip(p)
        if not p or constant(p):
            continue
        inner = top_split(p, '*/')
        if len(inner) > 1:
            out += factors(p)
        else:
            m = re.match(r'^(Max|Min)\s*\((.*)\)$', p, re.S)
            if m:
                args = top_split(m.group(2), ',')
                sub = [f for a in args for f in factors(a)]
                out += sub[:1] if len(sub) <= 1 or all(len(factors(a)) <= 1 for a in args) else sub
            else:
                out.append(p)
    return out


def sites(text):
    """Every sized allocation: (call, start, end, size span, factors)."""
    m = mask(text)
    found = []
    for c in CALL.finditer(m):
        spans, close = split_args(m, c.end())
        if spans is None:
            continue
        i = SIZE_ARG[c.group(1)]
        if i >= len(spans):
            continue
        s, e = spans[i]
        size = m[s:e]
        if 'sizeof' not in size or '*' not in size:
            continue
        found.append((c.group(1), c.start(), close + 1, spans, factors(size)))
    return found


def hidden_product(text, masked, start, factor):
    """True when the one count is a variable its function set to a product of counts."""
    name = re.sub(r'\s+', '', factor)
    if not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', name):
        return False
    fn = masked.rfind('\n{', 0, start)
    body = masked[fn:start]
    for m in re.finditer(r'(?<![A-Za-z0-9_])' + name + r'\s*(?<![<>=!])=(?!=)\s*([^;]*);', body):
        rhs = m.group(1)
        if '*' in rhs and len(factors(rhs)) >= 2:
            return True
    return False


PLAIN = ('palloc', 'palloc0', 'repalloc', 'MemoryContextAlloc', 'MemoryContextAllocZero', 'SPI_palloc')
files = subprocess.run(['git', 'ls-files', 'src/engine/*.c'], capture_output=True, text=True,
                       check=True).stdout.split()
linear, quadratic_huge = [], []
plain_quadratic = huge = 0
for rel in files:
    text = open(rel, encoding='utf-8', errors='replace').read()
    masked = mask(text)
    for call, start, end, spans, f in sites(text):
        line = text.count('\n', 0, start) + 1
        shown = re.sub(r'\s+', ' ', text[start:end])[:90]
        if not f:
            continue
        product = len(f) >= 2 or hidden_product(text, masked, start, f[0])
        if call in PLAIN:
            if product:
                plain_quadratic += 1
            else:
                linear.append(f'{rel}:{line}: {shown}')
        else:
            huge += 1
            if product:
                quadratic_huge.append(f'{rel}:{line}: {shown}')
if linear:
    print('check-store-huge-alloc: FAIL -- a plain allocation sized by a count:', file=sys.stderr)
    for b in linear[:40]:
        print('  ' + b, file=sys.stderr)
    print('  Use palloc_extended(size, MCXT_ALLOC_HUGE), with MCXT_ALLOC_ZERO for palloc0;\n'
          '  repalloc_huge; MemoryContextAllocExtended; pdb_spi_palloc_huge. palloc stops at 1 GB:\n'
          '  134 million int64 slots, and SF100 has 282.6 million nodes.', file=sys.stderr)
    sys.exit(1)
if quadratic_huge:
    print('check-store-huge-alloc: FAIL -- a huge allocation of a product of counts:', file=sys.stderr)
    for b in quadratic_huge[:40]:
        print('  ' + b, file=sys.stderr)
    print('  An n * n array keeps the 1 GB limit: it refuses a large graph before the work\n'
          '  starts, and nothing else does.', file=sys.stderr)
    sys.exit(1)
print(f'check-store-huge-alloc: {huge} count-sized allocations are huge, '
      f'{plain_quadratic} products of counts keep the limit')
PYEOF

# A byte block the build grows per node (a str column's strings, the labels
# exception block: anything named *blk) must be a GsByteBuf grown with huge
# allocations, never a StringInfo: that caps at 1 GB (MaxAllocSize), and
# a string column over a large label holds more than that, so a
# StringInfo meets the cap partway through the build.
bad=$(grep -rnE "(append(Binary)?StringInfo(Char|String)?\(&[a-z_>-]*blk|StringInfoData +[a-z_]*blk\b)" \
      src/engine/csr/ --include='*.c' || true)
if [ -n "$bad" ]; then
    echo "check-store-huge-alloc: FAIL — a per-node byte block kept in a StringInfo (1 GB cap):" >&2
    echo "$bad" | sed 's/^/  /' >&2
    echo "  Use GsByteBuf / gs_bytebuf_append (huge allocations, bounded at 2 GB by the int32 offsets)." >&2
    exit 1
fi
# The delta-sized arrays: the view index over the delta (gs_delta_index_build)
# and the transaction's staging (the growth of gs_staged and of its index
# arrays) are sized by a bulk load's journal or transaction, tens of
# millions of entries, where a plain palloc refuses a large view or a
# large COPY.  Every allocation in those places is a huge one.
bad=$(awk '
    /^gs_delta_index_build\(void\)/ { w = 1 }
    /if \(gs_staged_count >= gs_staged_cap\)/ { w = 1 }
    /if \(gs_staged_ix_cap < gs_staged_cap\)/ { w = 1 }
    w && /[^_a-z](palloc0?|repalloc)\(/ && !/palloc0\(sizeof\(GsDeltaIndex\)\)/ { print FILENAME ":" NR ": " $0 }
    w && (/^}/ || /gs_staged_cap = newcap;/ || /gs_staged_ix_cap = gs_staged_cap;/) { w = 0 }
' src/engine/csr/graph_store.c)
if [ -n "$bad" ]; then
    echo "check-store-huge-alloc: FAIL — a plain palloc sized by the delta (the view index or the staging):" >&2
    echo "$bad" | sed 's/^/  /' >&2
    echo "  Use palloc_extended(size, MCXT_ALLOC_HUGE) / repalloc_huge: a bulk load's delta is tens of millions of entries." >&2
    exit 1
fi
# Any array of delta entries, view entries, rows or staged entries, wherever
# it is: the journal read, the row view, the collectors.
bad=$(grep -rnE "(\brepalloc|\bpalloc0?)\(.*sizeof\((DeltaEntry|GsViewEntry|GsRow|PdbStagedDelta)\)" \
      src/engine/csr/ --include='*.c' || true)
if [ -n "$bad" ]; then
    echo "check-store-huge-alloc: FAIL — a plain palloc of delta entries, view entries, rows or staged entries:" >&2
    echo "$bad" | sed 's/^/  /' >&2
    echo "  Use palloc_extended(size, MCXT_ALLOC_HUGE) / repalloc_huge: a bulk load's journal is tens of millions of entries." >&2
    exit 1
fi
echo "check-store-huge-alloc: OK (no count-sized plain allocation in src/engine/, no per-node StringInfo block, no plain palloc sized by the delta)"
