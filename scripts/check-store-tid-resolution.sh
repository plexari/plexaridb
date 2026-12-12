#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-tid-resolution.sh -- a base row's address resolves whatever
# fold segments are mapped.
#
# THE CLASS
#
# A row of the store's base is addressed by its position in the base.  The
# index access method hands those addresses to the table access method,
# and a DELETE or UPDATE by address resolves them the same way.  A lookup
# from a position to its node that refuses while a fold segment (a small
# file of folded delta changes beside the base) is mapped makes every
# index scan of the topology under a segment return the segment's rows
# alone, silently missing the base's rows.
#
# THE RULE
#
# graph_store_run_containing and graph_store_entry_at, the position
# lookups every address resolution goes through, read no segment state:
# the caller's view decides whether a base entry is still a row, by its
# edge id.  The one exception: entry_at refuses a base without edge ids
# while a segment is mapped (id 0 matches no view entry, so a segment's
# removal could not be seen), and that guard must stay.  And the
# permanent test, test/tap/t/059_store_index_under_segment.pl, still
# compares every index of the three graph tables with a sequential scan
# under a segment.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

GS = "src/engine/csr/graph_store.c"
TAP = "test/tap/t/059_store_index_under_segment.pl"
src = re.sub(r"/\*.*?\*/", "", open(GS).read(), flags=re.S)
bad = []


def body_of(text, name):
    m = re.search(r"^" + name + r"\s*\([^;{]*\)\s*\{", text, re.M)
    if m is None:
        return None
    i, depth = m.end(), 1
    while depth and i < len(text):
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        i += 1
    return text[m.end() - 1:i]


SEG = re.compile(r"\b(seg_count|seg_entries|seg_edge_entries|segs\b|graph_store_segments_\w+)")
GUARD = "if (gs.neighbor_edge_ids == NULL && gs.seg_count > 0) return false;"
for name in ("graph_store_run_containing", "graph_store_entry_at"):
    b = body_of(src, name)
    if b is not None:
        b = re.sub(r"\s+", " ", b)
    if b is not None and name == "graph_store_entry_at":
        if GUARD not in b:
            bad.append(f"{GS}: graph_store_entry_at does not refuse a base without edge ids under a segment")
        b = b.replace(GUARD, "")
    if b is None:
        bad.append(f"{GS}: {name} is not defined")
    elif SEG.search(b):
        bad.append(f"{GS}: {name} reads segment state: a base address must resolve under a segment")
try:
    tap = open(TAP).read()
except OSError:
    tap = ""
for need in ("plexaridb.segmented_store = on", "pdb_graph_store_minor_fold()",
             "'pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload'",
             "SET enable_seqscan = off; SET enable_bitmapscan = off;"):
    if need not in tap:
        bad.append(f"{TAP}: the test of every graph-table index under a segment lacks {need}")
if bad:
    print("check-store-tid-resolution: a base row's address may not resolve under a segment:")
    print("\n".join("  " + b for b in bad))
    sys.exit(1)
print("check-store-tid-resolution: base addresses resolve under segments; TAP 059 compares every graph-table index")
PY
