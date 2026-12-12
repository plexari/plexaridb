#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-undirected-view-counts.sh -- a count reads each relationship once.
#
# THE CLASS
#
# The view pdb_edges_undirected shows every relationship twice, once in
# each direction.  That suits an algorithm that walks neighbours or
# collects a set of endpoints, but a count over it is doubled: count(*)
# over the view is twice the relationship count, and a degree built by
# taking from_node and to_node over the view with UNION ALL counts every
# relationship four times at its ends.  The graph summary, degree
# distribution, degree histogram, average degree and graph information
# functions all reported doubled figures this way.
#
# THE RULE
#
# In src/**/*.c and sql/**/*.sql (the frozen version scripts aside), a
# line that names pdb_edges_undirected fails when it
#   - holds count( -- a count over the view; count pdb_edges instead, or
#   - projects one endpoint (from_node AS or to_node AS) within three
#     lines of a UNION ALL -- a degree summed over both directions of the
#     view; take both endpoints of pdb_edges instead.
# A plain UNION (which removes duplicates) and a neighbour walk pass.

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 -I - "$ROOT" <<'EOF'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
files = [p for p in root.joinpath("src").rglob("*.c")]
files += [p for p in root.joinpath("sql").rglob("*.sql")
          if "versions" not in p.relative_to(root).parts]

view = re.compile(r"pdb_edges_undirected", re.I)
count = re.compile(r"\bcount\s*\(", re.I)
endpoint = re.compile(r"\b(from_node|to_node)\s+AS\b", re.I)
union_all = re.compile(r"\bUNION\s+ALL\b", re.I)

findings = []
for path in sorted(files):
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError:
        continue
    rel = path.relative_to(root)
    for i, line in enumerate(lines):
        if not view.search(line):
            continue
        if count.search(line):
            findings.append(f"{rel}:{i + 1}: a count over pdb_edges_undirected "
                            "counts each relationship twice")
            continue
        if endpoint.search(line):
            near = lines[max(0, i - 3):i + 4]
            if any(union_all.search(n) for n in near):
                findings.append(f"{rel}:{i + 1}: one endpoint of pdb_edges_undirected "
                                "summed with UNION ALL counts each relationship "
                                "four times")

if findings:
    for f in findings:
        print(f)
    print(f"check-undirected-view-counts: FAIL -- {len(findings)} doubled count(s); "
          "count pdb_edges, or take both endpoints of pdb_edges")
    sys.exit(1)
print("check-undirected-view-counts: OK")
EOF
