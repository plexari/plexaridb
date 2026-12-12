#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-kept-plans.sh — a statement's plan is kept by SPI, never by hand.
#
# THE CLASS
#
# The executor keeps plans for the session, some under nothing but the
# statement's text, so one plan serves every role that runs that text.
# That is safe only because PostgreSQL's plan cache analyses a plan that
# depends on row security again when the role or row_security changes,
# and plans it again after a change to what it reads.  A plan made with
# the planner directly and held in a variable has none of that: kept past
# its statement, it would answer a restricted role with the rows of
# whoever planned it.
#
# WHAT IT FLAGS
#
# A call to the planner or the executor's entry points (pg_plan_query,
# pg_plan_queries, CreateQueryDesc, ExecutorStart) in C under src/ or
# enterprise/src/, outside the sites listed below with their reasons.
#
# scripts/check-rule-teeth.sh holds it to this.
# Pass a repository root to check another tree (the teeth do).
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob, re, sys

# file -> why it may plan and run by hand.
ALLOWED = {
    # A policy's sub-select, planned for one role and dropped when the
    # role, the settings or the catalog change (its own generation count).
    "src/query/cypher/cypher_visibility.c",
}
CALL = re.compile(r'\b(pg_plan_query|pg_plan_queries|CreateQueryDesc|ExecutorStart)\s*\(')
bad = []
files = glob.glob("src/**/*.c", recursive=True) + glob.glob("enterprise/src/**/*.c", recursive=True)
for path in sorted(files):
    if path in ALLOWED:
        continue
    for n, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if re.match(r'\s*(/\*|\*|//)', line):
            continue
        m = CALL.search(line)
        if m:
            bad.append("%s:%d: %s plans or runs a statement outside SPI; a plan kept "
                       "this way is not analysed again for another role" % (path, n, m.group(1)))
if bad:
    print("\n".join(bad))
    print("check-kept-plans: FAIL (%d)" % len(bad))
    sys.exit(1)
print("check-kept-plans: OK")
PY
