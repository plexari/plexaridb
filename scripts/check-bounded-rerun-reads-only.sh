#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-bounded-rerun-reads-only.sh -- a hop's input is run more than
# once only in a statement that writes nothing.
#
# THE CLASS
#
# Under a LIMIT, a hop runs the hop below it under a bound and, when its
# own answer comes back short, runs it again under a wider one
# (exec_expand_under_limit).  The hop below is a whole plan: in
# `CREATE (m) WITH m MATCH (a)-->(b)-->(c) RETURN c LIMIT 5` the CREATE
# is part of it.  Running it again creates the node again, and a SET that
# adds one adds one each time.
#
# THE RULE
#
# exec_expand_under_limit takes a hop below only where ctx->reads_only
# holds, in the same condition that finds it; exec_expand_bounded, which
# makes the runs and is called from nowhere else, restores the hop's limit
# in PG_FINALLY; and no other function sets a hop's limit to a bound.  The regression test
# plexaridb_cypher_limit_pushdown counts the writes of a CREATE and a SET
# below a chain whose LIMIT the pattern cannot fill.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 - src/query/cypher/cypher_exec_traverse.c <<'PY'
import re, sys

path = sys.argv[1]
src = re.sub(r"/\*.*?\*/", "", open(path, encoding="utf-8").read(), flags=re.S)
m = re.search(r"^exec_expand_under_limit\(.*?^}", src, re.S | re.M)
bad = []
if not m:
    bad.append(f"{path}: exec_expand_under_limit not found")
else:
    body = re.sub(r"\s+", " ", m.group(0))
    if "if (want > 0 && ctx->reads_only && exp->base.child != NULL && exp->base.child->tag == CYP_PLAN_EXPAND)" not in body:
        bad.append(f"{path}: exec_expand_under_limit bounds the hop below without testing ctx->reads_only; "
                   "a short bounded run is run again, and a write below it with it")
    b = re.search(r"^exec_expand_bounded\(.*?^}", src, re.S | re.M)
    runs = re.sub(r"\s+", " ", b.group(0)) if b else ""
    if not re.search(r"PG_FINALLY\(\); \{ below->limit_hint = saved;", runs):
        bad.append(f"{path}: exec_expand_bounded does not restore the hop's limit in PG_FINALLY")
    if len(re.findall(r"\bexec_expand_bounded\s*\(", src)) != 3:
        bad.append(f"{path}: exec_expand_bounded is called from outside exec_expand_under_limit")
    rest = src.replace(m.group(0), "").replace(b.group(0) if b else "", "")
    if re.search(r"->limit_hint\s*=\s*(?!\(int\) adjusted|-1;|srt->top_k)[^=;]*bound", rest):
        bad.append(f"{path}: a hop's limit is set to a bound outside exec_expand_under_limit")
if bad:
    print("check-bounded-rerun-reads-only: FAILED")
    print("\n".join(bad))
    sys.exit(1)
print("check-bounded-rerun-reads-only: a hop's input is run again only where the statement writes nothing")
PY
