#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-statement-settings.sh — a planner setting changed for one statement
# ends with that statement.
#
# THE CLASS
#
# SET LOCAL lasts until the transaction ends, not until the statement that
# wanted it has run.  The executor once set plan_cache_mode to
# force_custom_plan this way for a multi-hop read: every later statement of
# the transaction, the engine's kept plans and the caller's own prepared
# statements alike, was then planned afresh on each execution, which under
# row security costs milliseconds a statement.  A setting put back by a
# second SET LOCAL to "on" or DEFAULT is the same mistake: it overrides what
# the caller had set.
#
# The right form saves the setting in a nesting level (NewGUCNestLevel,
# set_config_option with GUC_ACTION_SAVE) and closes the level when the
# statement has run (AtEOXact_GUC).
#
# WHAT IT FLAGS
#
# SET LOCAL, in any letter case, on a line of C under src/ or
# enterprise/src/ that is not a comment, outside the sites listed below
# with their reasons.  It does not read the SQL modules, nor
# set_config_option calls that name the transaction as their scope.
#
# scripts/check-rule-teeth.sh holds it to this.
# Pass a repository root to check another tree (the teeth do).
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob, re, sys

# file -> the settings it may SET LOCAL, each for a transaction that is the
# engine's own or a setting meant to last.
ALLOWED = {
    # A background worker's own transaction.
    "src/engine/csr/csr_janitor.c": {"search_path"},
    # The extension's start-up statements, in their own transaction.
    "src/runtime/init/plexaridb_init.c": {"search_path"},
    # The configured Cypher statement timeout, armed for the statements
    # that follow in the caller's transaction.
    "src/query/cypher/cypher_query.c": {"statement_timeout"},
}
bad = []
files = glob.glob("src/**/*.c", recursive=True) + glob.glob("enterprise/src/**/*.c", recursive=True)
for path in sorted(files):
    for n, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if re.match(r'\s*(/\*|\*|//)', line):
            continue
        for m in re.finditer(r'\bSET\s+LOCAL\s+([a-z_.]+)', line, re.I):
            if m.group(1) not in ALLOWED.get(path, set()):
                bad.append("%s:%d: SET LOCAL %s outlives its statement; save it in a "
                           "nesting level and close the level" % (path, n, m.group(1)))
if bad:
    print("\n".join(bad))
    print("check-statement-settings: FAIL (%d)" % len(bad))
    sys.exit(1)
print("check-statement-settings: OK")
PY
