#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-prune-decision.sh — a destination's properties are pruned by one
# decision, prune_dst_props.
#
# THE CLASS
#
# An Expand or VarExpand may build its destination without properties
# (skip_dst_props) only when nothing reads them.  Readers sit in two
# places: the operators above it, and the operator's own predicates the
# executor evaluates in C over the rows it builds (an undirected Expand's
# WHERE, which its SQL cannot apply per endpoint; a VarExpand's
# post-filter).  A pruning site that asks only part of that (only the
# operators above, or only an Aggregate's items) builds rows whose
# properties the C predicate then reads as null: an undirected
# `WHERE n2.name STARTS WITH 'i'` drops rows it should keep, and a SET
# over the same match changes too few edges.  So one function,
# prune_dst_props, makes the decision.
#
# WHAT IT FLAGS
#
# An assignment `skip_dst_props = true` anywhere in src/ outside the
# function prune_dst_props in src/query/cypher/cypher_planner.c.  A new
# pruning site calls prune_dst_props (with `above` the operator, the
# outer Expand of a chain, or NULL where the caller proves the readers
# above are served), so the operator's own C-evaluated reads are always
# asked.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

FUNC = re.compile(r"^([a-z_][a-z0-9_]*)\(")
ASSIGN = re.compile(r"(->|\.)\s*skip_dst_props\s*=\s*true\s*;")
bad = []
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    fn = "?"
    in_comment = False
    for no, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        m = FUNC.match(line)
        if m:
            fn = m.group(1)
        code = line
        if in_comment:
            if "*/" not in code:
                continue
            code = code.split("*/", 1)[1]
            in_comment = False
        code = re.sub(r"/\*.*?\*/", "", code)
        if "/*" in code:
            code, in_comment = code.split("/*", 1)[0], True
        code = code.split("//", 1)[0]
        if ASSIGN.search(code) and not (
                path.endswith("src/query/cypher/cypher_planner.c")
                and fn == "prune_dst_props"):
            bad.append(f"{path}:{no}: skip_dst_props set in {fn}(), "
                       f"not through prune_dst_props")
if bad:
    print("check-prune-decision: a destination's properties are pruned "
          "only by prune_dst_props (it asks the readers above and the "
          "operator's own C-evaluated predicates):")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-prune-decision: OK -- every skip_dst_props goes through "
      "prune_dst_props")
PY
