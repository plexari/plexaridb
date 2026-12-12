#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-executor-sql-functions.sh — every function the query engine's SQL
# calls is defined by the extension.
#
# THE CLASS
#
# The runtime modules (sql/modules/) are an optional install step; CREATE
# EXTENSION alone does not load them.  A fast path whose SQL calls a
# function only a module defines works in every regress database (the
# template loads the modules) and fails after CREATE EXTENSION alone, with
# "function does not exist" on the first query shape that reaches it.
#
# WHAT IT FLAGS
#
# A `pdb_*(` call inside a string literal in src/query/**/*.c whose name is
# not in the extension's function inventory
# (sql/generated/extension_functions.txt).  Skipped, because they are not
# calls: a name preceded by INTO, TABLE, UPDATE or JOIN (a table before
# its column list, schema-qualified or not), and the Cypher-level names
# listed below.
#
# It also flags a function that writes a call to a set-valued walk
# without calling that walk's admission helper.  pdb_friends_within()
# returns each node within the depth once and never the start node,
# while a variable-length pattern yields one row per trail, and a trail
# may end where it began.  Used without a guard, the walk drops repeated
# destinations from a read that keeps them, and drops the start node
# from a read that a closed trail reaches.  friends_walk_admits() admits
# the walk only for a consumer that ignores repeats and decides the
# start node itself.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

INVENTORY = "sql/generated/extension_functions.txt"
# Cypher functions named in messages, not SQL calls
CYPHER_LEVEL = {"pdb_sql"}

inv = set()
for line in open(INVENTORY, encoding="utf-8"):
    line = line.strip()
    if line and not line.startswith("#"):
        inv.add(line.split("(", 1)[0].strip())

# set-valued walk -> the helper every function that calls it must call
SET_WALKS = {"pdb_friends_within": "friends_walk_admits("}

CALL = re.compile(r"(\b\w+\s+)?(?:%s\.|\b\w+\.)?\b(pdb_[a-z0-9_]+)\s*\(")
LIT = re.compile(r'"((?:[^"\\]|\\.)*)"')
FUNC = re.compile(r"^([a-z_][a-z0-9_]*)\(")
NOT_CALL = {"into", "table", "update", "join"}
bad = []


def check_walks(path, fn, walks, code):
    for walk, no in walks.items():
        if SET_WALKS[walk] not in code:
            bad.append(f"{path}:{no}: {walk}() written in {fn}() without "
                       f"{SET_WALKS[walk]}) (a set answers a per-trail hop "
                       f"only where repeats do not count)")


for path in sorted(glob.glob("src/query/**/*.c", recursive=True)):
    in_comment = False
    fn, fn_code, walks = "?", [], {}
    for no, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        m = FUNC.match(line)
        if m:
            check_walks(path, fn, walks, "".join(fn_code))
            fn, fn_code, walks = m.group(1), [], {}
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
        fn_code.append(code)
        for lit in LIT.findall(code):
            for m in CALL.finditer(lit):
                prev = (m.group(1) or "").strip().lower()
                name = m.group(2)
                if name in SET_WALKS and prev not in NOT_CALL:
                    walks.setdefault(name, no)
                if prev in NOT_CALL or name in CYPHER_LEVEL or name in inv:
                    continue
                bad.append(f"{path}:{no}: {name}() is not defined by the "
                           f"extension")
    check_walks(path, fn, walks, "".join(fn_code))
if bad:
    print("check-executor-sql-functions: the engine's SQL calls a function "
          "CREATE EXTENSION does not define, or a set-valued walk unguarded:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-executor-sql-functions: OK -- every pdb_* function the engine's "
      "SQL calls is in the extension, every set-valued walk admitted")
PY
