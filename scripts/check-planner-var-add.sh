#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-planner-var-add.sh -- the Cypher planner adds a variable to its
# table through planner_var_add() and nowhere else.
#
# THE CLASS
#
# The planner keeps one flag per variable (var_bound: is the variable bound
# by the plan built so far) in an array beside the variable table, and its
# loops over the flags run to the table's count.  The planner adds
# variables of its own while it plans.  Each such place once grew the array
# by hand, and the places that did not left every later loop reading and
# writing past the array's end: scoping decided from whatever byte followed
# it, and a write there landed in the next allocation.
#
# THE RULE
#
# In src/query/cypher/cypher_planner.c, cypher_var_table_add() is called on
# the planner's own table (p->vars, through any pointer to the planner)
# only inside planner_var_add(), which grows var_bound with the table.  A
# call on another table (the analyzer's imports, the table planning starts
# from) is not the planner's and is left alone.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

path = "src/query/cypher/cypher_planner.c"
lines = open(path).read().split("\n")
call = re.compile(r"cypher_var_table_add\(\s*(?:\w+->)*p->vars\b")
func = None
bad = []
inside = 0
for i, line in enumerate(lines):
    m = re.match(r"^(\w+)\(", line)
    if m:
        func = m.group(1)
    if call.search(line):
        if func == "planner_var_add":
            inside += 1
        else:
            bad.append(f"{path}:{i + 1}: cypher_var_table_add() on the planner's table outside "
                       f"planner_var_add(); var_bound is not grown for the new variable")
for b in bad:
    print(b)
if bad:
    sys.exit(1)
if inside != 1:
    print(f"check-planner-var-add: planner_var_add() should hold the one call, found {inside}")
    sys.exit(1)
adds = sum(1 for l in lines if re.search(r"\bplanner_var_add\(", l)) - 1
print(f"check-planner-var-add: {adds} variable adds in the planner, all through planner_var_add()")
PY
