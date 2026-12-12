#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-upgradable-columns.sh -- no table the extension creates has a column
# pg_upgrade refuses.
#
# THE CLASS
#
# pg_upgrade refuses a cluster with a column of a reg* type whose OIDs it
# does not keep ("Checking for reg* data types in user tables ... fatal"),
# so one such column in a table the extension creates (a regconfig column
# naming a full-text configuration, say) makes no cluster with the
# extension installed upgradable at all.
#
# THE RULE
#
# No CREATE TABLE body or ADD COLUMN in sql/extension/ or sql/modules/
# declares a column of regproc, regprocedure, regoper, regoperator,
# regconfig, regdictionary, regnamespace or regcollation (regclass, regtype
# and regrole pg_upgrade carries).  Store the object's name as text and cast
# where it is used.
#
# test/tap/t/046_pg_upgrade_store.pl runs pg_upgrade.  Pass a repository
# root to check another tree.  Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, re, sys

BAD = r"(regproc|regprocedure|regoper|regoperator|regconfig|regdictionary|regnamespace|regcollation)"
files = sorted(f for f in glob.glob("sql/extension/*.sql") + glob.glob("sql/modules/**/*.sql", recursive=True))
bad, tables = [], 0
for f in files:
    t = re.sub(r"--[^\n]*", "", open(f, encoding="utf-8").read())
    for m in re.finditer(r"CREATE\s+(?:UNLOGGED\s+|TEMP\s+|TEMPORARY\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?([\w.]+)\s*\(", t, re.I):
        depth, j = 1, m.end()
        while j < len(t) and depth:
            depth += {"(": 1, ")": -1}.get(t[j], 0)
            j += 1
        tables += 1
        for c in re.finditer(r"(?:^|,)\s*(\w+)\s+" + BAD + r"\b", t[m.end():j - 1], re.I | re.M):
            bad.append(f"{f}: {m.group(1)}.{c.group(1)} is a {c.group(2).lower()} column")
    for c in re.finditer(r"ADD\s+COLUMN\s+(?:IF\s+NOT\s+EXISTS\s+)?(\w+)\s+" + BAD + r"\b", t, re.I):
        bad.append(f"{f}: added column {c.group(1)} is a {c.group(2).lower()} column")
if tables < 50:
    bad.append(f"only {tables} CREATE TABLE statements found: the rule is not looking where the tables are")
if bad:
    print("check-upgradable-columns: pg_upgrade would refuse a cluster with the extension:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-upgradable-columns: ok ({tables} tables)")
PY
