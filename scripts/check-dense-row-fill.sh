#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-dense-row-fill.sh -- a node's neighbour row in an n-by-n list never
# takes a self-loop twice.
#
# THE CLASS
#
# Several graph algorithms keep each node's neighbours in a dense array with
# a row of n slots per node (list[node * n + count[node]++] = neighbour) and
# fill it from both ends of a relationship:
#
#     list[a * n + count[a]++] = b;
#     list[b * n + count[b]++] = a;
#
# A self-loop has a == b, so both writes land in one row.  A node adjacent to
# every other node and to itself then holds n + 1 entries: the last one
# overwrites the next node's first neighbour, or, in the last row, writes past
# the allocation.  Node2vec, biconnected components, overlapping communities
# and tree recognition all did.
#
# THE RULE
#
# In src/engine/algorithms, the second write of such a pair -- a write into
# the other end's row with the first end as its value -- has the two ends'
# inequality (b != a, or a != b) in the eight lines before it: an if around
# the write or a condition on the whole pair.
#
# Usage: scripts/check-dense-row-fill.sh [root]

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="${1:-.}"

python3 - "$ROOT" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1]
# list[(Size) X * n + count[X]++] = Y;
FILL = re.compile(r"(\w+)\[(?:\(Size\)\s*)?(\w+)\s*\*\s*n\s*\+\s*(\w+)\[\2\]\+\+\]\s*=\s*(\w+)\s*;")
bad = []
fills = 0
for f in sorted(glob.glob(os.path.join(root, "src/engine/algorithms/**/*.c"), recursive=True)):
    lines = open(f, encoding="utf-8", errors="replace").read().split("\n")
    for i, line in enumerate(lines):
        m = FILL.search(line)
        if not m:
            continue
        arr, x, cnt, y = m.groups()
        # the first write of a pair: is the mirrored write within three lines?
        for k in range(i + 1, min(i + 4, len(lines))):
            m2 = FILL.search(lines[k])
            if m2 and m2.group(1) == arr and m2.group(2) == y and m2.group(4) == x:
                fills += 1
                window = "\n".join(lines[max(0, k - 8):k + 1])
                guard = re.compile(r"\b%s\s*!=\s*%s\b|\b%s\s*!=\s*%s\b" % (y, x, x, y))
                if not guard.search(window):
                    rel = os.path.relpath(f, root)
                    bad.append(f"{rel}:{k + 1}: {arr}[{y} * n + ...] takes a self-loop a second time "
                               f"in one row; guard it with {y} != {x}")
                break
if bad:
    print("check-dense-row-fill: FAIL -- a dense neighbour row can take n + 1 entries")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-dense-row-fill: OK ({fills} two-sided row fills, each guarded against a self-loop)")
PY
