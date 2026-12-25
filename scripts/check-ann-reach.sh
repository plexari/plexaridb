#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-ann-reach.sh -- a search that a pgvector index can answer returns
# as many rows as it was asked for.
#
# THE CLASS
#
# pgvector ends an index scan by itself: an HNSW scan after hnsw.ef_search
# rows, 40 by default, before pgvector 1.0, and an IVFFlat scan after
# ivfflat.probes lists.  A
# query that orders by a distance and wants more rows gets the short list
# and no sign that rows are missing, and only once an index exists, so a
# test without one passes.
#
# THE RULE
#
# Every SQL function in sql/ that orders by a pgvector distance operator
# calls _pdb_ann_reach, which makes the scan able to return that many rows,
# and _pdb_ann_restore, which gives the session its settings back.
#
# Usage: scripts/check-ann-reach.sh [root]   (the root defaults to the
# repository; scripts/check-rule-teeth.sh runs it on a mutated copy)

set -uo pipefail
ROOT="${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - "$ROOT" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
files = sorted((root / "sql/extension").glob("*.sql")) + sorted((root / "sql/modules").rglob("*.sql"))
start = re.compile(r"^CREATE (?:OR REPLACE )?(?:FUNCTION|PROCEDURE)\s+(?:\w+\.)?(\w+)", re.M | re.I)
searches, bad = 0, []
for path in files:
    text = re.sub(r"/\*.*?\*/|--[^\n]*", "", path.read_text(encoding="utf-8"), flags=re.S)
    found = list(start.finditer(text))
    for i, m in enumerate(found):
        body = text[m.start():found[i + 1].start() if i + 1 < len(found) else len(text)]
        # The three distances, as OPERATOR(schema.<=>) or bare.
        if not re.search(r"<=>|<->|<#>", body) or not re.search(r"\bORDER\s+BY\b", body, re.I):
            continue
        searches += 1
        for helper in ("_pdb_ann_reach", "_pdb_ann_restore"):
            if not re.search(rf"\b{helper}\(", body):
                bad.append(f"{path.relative_to(root)}: {m[1]} orders by a pgvector distance without {helper}")
if not searches:
    bad.append("no search over a pgvector distance found; this rule no longer reads the sources")
for b in bad:
    print(f"check-ann-reach: {b}")
if bad:
    sys.exit(1)
print(f"check-ann-reach: OK ({searches} searches ask the index for as many rows as they return)")
PY
