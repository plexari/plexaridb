#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-count-empty-input.sh — an ungrouped aggregate returns one row, even
# over no input.
#
# THE CLASS
#
# A count pushdown runs its input plan first and, when that yields no
# rows, returns at once.  An empty result is right for a grouped count (no
# groups) and wrong for an ungrouped one, which answers one row of 0.
# For `MATCH (a {id: x})-[:T*1..3]->(b)-[:U]->(c) RETURN count(*)` over an
# anchor with no hop, a pushdown that returns no row disagrees with the
# store's count fast path, which answers {"n": 0}.
#
# WHAT IT FLAGS
#
# In src/query/cypher/cypher_exec_agg.c, a function with an empty-input
# branch (`row_count == 0`) that returns an empty result set
# (cypher_rs_init, no count_result_row in the branch) when the function
# neither requires a group key before it (a `group_count == 0`,
# `group_count < 1` or `group_count != N` test that declines) nor returns the zero
# row in that branch.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

PATH = "src/query/cypher/cypher_exec_agg.c"
FUNC = re.compile(r"^([a-z_][a-z0-9_]*)\(")
EMPTY = re.compile(r"row_count\s*==\s*0")
# a decline of the ungrouped aggregate: the function serves groups only
GROUPED_ONLY = re.compile(
    r"group_count\s*(==\s*0|<\s*1|!=\s*[1-9]\d*)\s*(\|\||\))")
lines = open(PATH, encoding="utf-8", errors="replace").read().split("\n")
bad = []
fn, fn_start = "?", 0
for i, line in enumerate(lines):
    m = FUNC.match(line)
    if m:
        fn, fn_start = m.group(1), i
    if not EMPTY.search(line.split("//", 1)[0]):
        continue
    # the branch: through the first `return rs` (an empty result) within
    # the next lines; a zero-row return before it serves the ungrouped case
    branch = []
    for j in range(i, min(i + 12, len(lines))):
        branch.append(lines[j])
        if re.search(r"\breturn\s+rs\s*;", lines[j]):
            break
    text = "\n".join(branch)
    if "cypher_rs_init" not in text or "count_result_row" in text:
        continue
    before = "\n".join(lines[fn_start:i])
    if GROUPED_ONLY.search(before):
        continue
    bad.append(f"{PATH}:{i + 1}: {fn}(): an empty input returns no row, and "
               f"nothing before it requires a group key")
if bad:
    print("check-count-empty-input: an ungrouped aggregate could return no "
          "row over an empty input (it answers one row of 0):")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-count-empty-input: OK -- every empty-input return is grouped-only "
      "or the zero row")
PY
