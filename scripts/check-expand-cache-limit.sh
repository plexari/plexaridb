#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-expand-cache-limit.sh -- a hop's prepared statement is found by
# the LIMIT's count, not by whether there is one.
#
# THE CLASS
#
# A hop's SQL statement is prepared once for a shape and kept for the
# session, found again by a key of the shape's parts.  Whatever the
# statement's text holds as a literal must be in that key.  The text holds
# a row limit worked out from the pushed LIMIT (and a top-K form the count
# itself); a key that records only that a LIMIT is present runs the first
# statement's limit for every later one of the shape, so LIMIT 700 after
# LIMIT 5 stops at the 100 rows the first one's text allows.
#
# THE RULE
#
# The shape key (ExpandPlanShapeKey, cypher_exec_traverse.c) holds the count
# (limit_hint, an integer set from the hop's limit_hint) and no flag in
# its place.  The regression test plexaridb_cypher_limit_pushdown runs
# the pair in one session.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 - src/query/cypher/cypher_exec_traverse.c <<'PY'
import re, sys

path = sys.argv[1]
src = re.sub(r"/\*.*?\*/", "", open(path, encoding="utf-8").read(), flags=re.S)
flat = re.sub(r"\s+", " ", src)
bad = []
if re.search(r"\bbool\s+has_limit_hint\b", src) or "key->has_limit_hint" in src:
    bad.append(f"{path}: the hop's plan key records only that a LIMIT is present")
if not re.search(r"\bint32\s+limit_hint;", src) or \
   "key->limit_hint = (exp->limit_hint > 0) ? exp->limit_hint : 0;" not in flat:
    bad.append(f"{path}: the hop's plan key does not hold the LIMIT's count")
if bad:
    print("check-expand-cache-limit: FAILED")
    print("\n".join(bad))
    sys.exit(1)
print("check-expand-cache-limit: a hop's prepared statement is keyed by its LIMIT's count")
PY
