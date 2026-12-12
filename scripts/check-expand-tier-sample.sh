#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-expand-tier-sample.sh — an expand tier that returns its own rows
# enforces a hop's per-source sample or declines on it.
#
# THE CLASS
#
# A relationship pattern may sample its neighbours per source,
# `-[:T LIMIT n]->` (the Expand's sample_limit).  The general executor's
# loop that hands each source its neighbours takes n per source; a tier
# that answers with its own result set bypasses that loop.  A tier that
# fuses the scan and the Expand into one JOIN returning every neighbour
# gives `-[:T LIMIT 2]->` all of a source's neighbours, at the defaults
# and with every fast-path setting off; when no switch turns the tier
# off, the fast-path differential cannot see the difference either.
#
# WHAT IT FLAGS
#
# In src/query/cypher/cypher_exec_traverse.c and cypher_exec.c, a try_*
# function returning a CypherResultSet that touches a CypherPlanExpand
# and never names sample_limit.  The aggregate tiers are held by
# check-count-tier-constraints.sh, whose list includes sample_limit.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

FILES = ["src/query/cypher/cypher_exec_traverse.c",
         "src/query/cypher/cypher_exec.c"]
bad = []
for path in FILES:
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    funcs, cur = [], None
    for i, l in enumerate(lines):
        m = re.match(r"^([a-z_][a-z0-9_]*)\(", l)
        if m:
            cur = [m.group(1), i + 1, []]
            funcs.append(cur)
        if cur:
            cur[2].append(l.split("//", 1)[0])
    for name, start, body in funcs:
        if not name.startswith("try_"):
            continue
        head = "\n".join(lines[max(0, start - 3):start])
        if "CypherResultSet" not in head:
            continue
        text = "\n".join(body)
        if re.search(r"CypherPlanExpand\s*\*", text) and "sample_limit" not in text:
            bad.append(f"{path}:{start}: {name}() serves an Expand and never "
                       f"names sample_limit (enforce the sample or decline)")
if bad:
    print("check-expand-tier-sample: an expand tier ignores a hop's sample:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-expand-tier-sample: OK -- every expand tier enforces or declines "
      "a per-source sample")
PY
