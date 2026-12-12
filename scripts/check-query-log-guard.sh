#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-query-log-guard.sh -- the query path writes to the server log only
# when asked.
#
# THE CLASS
#
# PostgreSQL writes a LOG message to the server log whatever
# log_min_messages says short of FATAL, so an elog(LOG) the query path
# reaches on every call formats and writes a line per call.  One in a
# variable-length walk, for example, writes a line per source node of
# every walk any client runs.
#
# THE RULE
#
# Every elog(LOG ...) or ereport(LOG ...) under src/query/ is one of:
#   - guarded by plexaridb.log_expand_sql, the tracing switch, named
#     within the 25 lines before it (the `if` around it);
#   - in a logging helper whose function returns early when the switch is
#     off (`if (!plexaridb_log_expand_sql)` and a `return`);
#   - marked `log-ok: <why>` on the line before: a message that fires once
#     per event an operator should see, not once per query.
#
# KNOWN LIMITS: the 25-line window is a heuristic.  A guard block that
# closed within it still passes the LOG after it.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re

log_call = re.compile(r"\b(elog|ereport)\s*\(\s*LOG\b")
func_start = re.compile(r"^[A-Za-z_][A-Za-z_0-9]*\s*\(")
guard = re.compile(r"\bplexaridb_log_expand_sql\b")
early_return = re.compile(r"if\s*\(\s*!\s*plexaridb_log_expand_sql\s*\)")
bad = []
for path in sorted(glob.glob("src/query/**/*.c", recursive=True)):
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    start = 0
    for i, line in enumerate(lines):
        if func_start.match(line):
            start = i
        if not log_call.search(line):
            continue
        if i > 0 and "log-ok:" in lines[i - 1]:
            continue
        if any(guard.search(l) for l in lines[max(start, i - 25):i]):
            continue
        helper = False
        for j in range(start, i):
            if early_return.search(lines[j]) and any(
                    "return" in l for l in lines[j:j + 3]):
                helper = True
                break
        if helper:
            continue
        bad.append(f"{path}:{i + 1}: {line.strip()}")
if bad:
    print("check-query-log-guard: a LOG message the query path writes on every call:")
    print("\n".join("  " + b for b in bad))
    print("Guard it with plexaridb_log_expand_sql, or mark a once-per-event message")
    print("with `log-ok: <why>` on the line before.")
    raise SystemExit(1)
print("check-query-log-guard: every LOG message in the query path is guarded or once per event")
PY
