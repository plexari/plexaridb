#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-command-results.sh -- every database command returns the rows its
# executor builds.
#
# THE CLASS
#
# A database command (CREATE/DROP/SHOW of databases, constraints, indexes
# and procedures, SHOW FUNCTIONS/SETTINGS/TRANSACTIONS, TERMINATE
# TRANSACTIONS, ANALYZE GRAPH) answers with rows its executor builds, which
# pdb_cypher returns unprojected.  pdb_cypher returns them only for the
# plan nodes it names; any other plan without a projection is a write whose
# rows are dropped in favour of its counters.  A command left off that list
# builds its status row and then loses it, with no error.
#
# THE RULE
#
#   1. cypher_command_returns_rows (src/query/cypher/cypher_query.c) names,
#      as cases returning true, exactly the command plan nodes -- the
#      CypherPlanTag members from CYP_PLAN_CREATE_CONSTRAINT up to
#      CYP_PLAN_USE_GRAPH (src/query/cypher/cypher_plan.h) -- and
#      CYP_PLAN_CALL, and no other tag.
#   2. A plan node outside that range whose executor (dispatched in
#      src/query/cypher/cypher_exec.c) builds its rows the way commands do,
#      through exec_spi_to_jsonb_rs, fails: a command declared outside the
#      range would be missed by rule 1.
#   3. Each command has a row, under its plan node's name
#      (cypher_plan_tag_name in cypher_planner.c), in the per-command
#      section of test/sql/plexaridb_cypher_database.sql, which records the
#      rows each returns.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

PLAN_H = "src/query/cypher/cypher_plan.h"
QUERY_C = "src/query/cypher/cypher_query.c"
EXEC_C = "src/query/cypher/cypher_exec.c"
PLANNER_C = "src/query/cypher/cypher_planner.c"
TEST = "test/sql/plexaridb_cypher_database.sql"
SECTION = "Every database command returns the rows its executor builds"

errors = []


def read(path):
    with open(path) as f:
        return f.read()


def strip_comments(s):
    return re.sub(r"/\*.*?\*/|//[^\n]*", "", s, flags=re.S)


def body_of(src, name):
    m = re.search(r"\n" + re.escape(name) + r"\([^;{]*\)\s*\{", src)
    if not m:
        return None
    i, depth = m.end(), 1
    while depth:
        c = src[i]
        depth += c == "{"
        depth -= c == "}"
        i += 1
    return src[m.end():i]


# The command tags: the enum's members from CREATE_CONSTRAINT up to USE_GRAPH.
plan_h = strip_comments(read(PLAN_H))
enum = re.search(r"typedef enum\s*\w*\s*\{(.*?)\}\s*CypherPlanTag;", plan_h, re.S)
if not enum:
    sys.exit(f"check-command-results: no CypherPlanTag enum in {PLAN_H}")
tags = re.findall(r"\b(CYP_PLAN_\w+)\b", enum.group(1))
try:
    lo = tags.index("CYP_PLAN_CREATE_CONSTRAINT")
    hi = tags.index("CYP_PLAN_USE_GRAPH")
except ValueError as e:
    sys.exit(f"check-command-results: {e} in {PLAN_H}")
commands = tags[lo:hi]
expected = set(commands) | {"CYP_PLAN_CALL"}

# Rule 1: the helper names exactly those, each returning true.
query_c = strip_comments(read(QUERY_C))
helper = body_of(query_c, "cypher_command_returns_rows")
if helper is None:
    errors.append(f"{QUERY_C}: cypher_command_returns_rows is gone")
else:
    m = re.search(r"((?:\s*case\s+CYP_PLAN_\w+\s*:)+)\s*return\s+true\s*;", helper)
    named = set(re.findall(r"CYP_PLAN_\w+", m.group(1))) if m else set()
    every_case = set(re.findall(r"case\s+(CYP_PLAN_\w+)\s*:", helper))
    for t in sorted(expected - named):
        errors.append(f"{QUERY_C}: cypher_command_returns_rows does not name {t}: "
                      f"the command builds its rows and pdb_cypher drops them")
    for t in sorted(every_case - expected):
        errors.append(f"{QUERY_C}: cypher_command_returns_rows names {t}, which is not "
                      f"a command: its unprojected rows are not an answer")
    d = re.search(r"default\s*:\s*return\s+(\w+)\s*;", helper)
    if not d or d.group(1) != "false":
        errors.append(f"{QUERY_C}: cypher_command_returns_rows must end in "
                      f"'default: return false;': any other default returns a write's rows")
    if "cypher_command_returns_rows(top_tag)" not in query_c:
        errors.append(f"{QUERY_C}: pdb_cypher no longer asks cypher_command_returns_rows "
                      f"which rows to return")

# Rule 2: an executor outside the range that builds command-style rows.
exec_c = read(EXEC_C)
for tag, fn in re.findall(r"case (CYP_PLAN_\w+):\s*return (exec_\w+)\(", exec_c):
    if tag in expected:
        continue
    body = body_of(exec_c, fn)
    if body and "exec_spi_to_jsonb_rs(" in strip_comments(body):
        errors.append(f"{EXEC_C}: {fn} ({tag}) builds its rows as a command does, but "
                      f"{tag} lies outside the command tags in {PLAN_H}")

# Rule 3: a test row per command, under its plan name.
planner = read(PLANNER_C)
names = dict(re.findall(r"case (CYP_PLAN_\w+):\s*return \"(\w+)\";", planner))
test = read(TEST)
pos = test.find(SECTION)
if pos < 0:
    errors.append(f"{TEST}: the section '{SECTION}' is gone")
else:
    section = test[pos:]
    for t in sorted(expected):
        name = names.get(t)
        if name is None:
            errors.append(f"{PLANNER_C}: cypher_plan_tag_name has no name for {t}")
        elif not re.search(r"^\s*\(\d+,\s*'" + name + r"',", section, re.M):
            errors.append(f"{TEST}: no row for {name} ({t}) in '{SECTION}'")

if errors:
    print("check-command-results: a database command can lose the rows it builds:")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print(f"check-command-results: OK ({len(expected)} commands, each returned and tested)")
PY
