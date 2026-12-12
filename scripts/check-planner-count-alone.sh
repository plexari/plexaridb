#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-planner-count-alone.sh -- a regress test that counts planner runs
# runs with nothing beside it.
#
# THE CLASS
#
# pdb_expand_cache_stats()->>'planner_runs' counts every planning in the
# backend.  A role created, altered or dropped in any database leaves every
# backend's kept plans to be planned again, and the other regress tests do
# that all the time.  A test that reads the count while the runner's
# workers run beside it can read one planning more, by chance.
#
# THE RULE (test/run_regress.sh)
#
#  1. A test under test/sql that reads planner_runs is named in ALONE_TESTS.
#  2. Every ALONE_TESTS name is a test, and is in no other list
#     (SHARED_TESTS, LONG_TESTS).
#  3. The runner runs the alone list after every worker is done.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, os, re, sys

R = "test/run_regress.sh"
t = open(R, encoding="utf-8").read()


def names(var):
    m = re.search(r"^" + var + r"=\((.*?)^\)", t, re.S | re.M)
    if not m:
        return None
    return [s.split(":", 1)[0] for s in re.findall(r'"([^"]*)"', m.group(1))]


bad = []
alone = names("ALONE_TESTS")
shared = names("SHARED_TESTS") or []
m = re.search(r'^LONG_TESTS="(.*?)"', t, re.S | re.M)
long_ = m.group(1).split() if m else []
if alone is None:
    bad.append(f"{R}: ALONE_TESTS is gone")
    alone = []

for f in sorted(glob.glob("test/sql/*.sql")):
    name = os.path.basename(f)[:-4]
    code = re.sub(r"--[^\n]*", "", open(f, encoding="utf-8").read())
    if "planner_runs" in code and name not in alone:
        bad.append(f"{f}: reads planner_runs but is not in ALONE_TESTS; beside the other "
                   "tests' role changes its count moves by chance")
for name in alone:
    if not os.path.exists(f"test/sql/{name}.sql"):
        bad.append(f"{R}: ALONE_TESTS names {name}, which is no test")
    if name in shared or name in long_:
        bad.append(f"{R}: {name} is in ALONE_TESTS and another list")

body = t.split("<<'LOOP'", 1)[-1]
w = body.find("\n    wait\n")
a = body.find('for item in "${alone[@]}"; do run_one')
if w < 0 or a < w:
    bad.append(f"{R}: the alone list must run after the workers' wait")

if bad:
    print("check-planner-count-alone: a planner-run count can run beside other tests:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-planner-count-alone: ok ({len(alone)} tests run alone)")
PY
