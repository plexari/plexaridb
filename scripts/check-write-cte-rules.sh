#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-write-cte-rules.sh -- every table the extension writes through a
# data-modifying statement in WITH is one a rule is refused on.
#
# THE CLASS
#
# PostgreSQL refuses a DO ALSO, conditional or multi-action rule on the
# target of an INSERT, UPDATE, DELETE or MERGE inside WITH, and an INSTEAD
# rule there makes the write land elsewhere or nowhere.  One rule ON INSERT
# on the edge topology stops every relationship CREATE; a DO INSTEAD
# INSERT INTO elsewhere ... RETURNING on the nodes makes Cypher report
# nodes that are not in the graph.  The extension refuses such a rule when it is
# created (graph_rule_guard.c, through the object access hook), but only on
# the tables it lists: a new statement of that form over another table
# would bring the failure back.
#
# THE RULE
#
# 1. Every data-modifying CTE -- AS [NOT] [MATERIALIZED] (INSERT INTO |
#    UPDATE | DELETE FROM | MERGE INTO <table> -- in src/**/*.c (string
#    literals joined, comments dropped) and in sql/extension/**/*.sql and
#    sql/modules/**/*.sql (comments dropped, literals joined across quotes
#    and ||) writes a table named in pdb_rule_refused_tables
#    (src/engine/storage/graph_rule_guard.c).  A target this check cannot
#    read as a pdb_ table name fails too.
# 2. Every name in that list is written by such a CTE: the list is the
#    scan's, not a guess, and an entry left behind fails.
# 3. The object access hook (src/engine/csr/graph_store.c) hands each new
#    pg_rewrite row to pdb_rule_guard_post_create.
#
# KNOWN LIMITS: a statement built from pieces the scan cannot join (a
# table name from a variable) is read as its placeholder (%s., %I.) and the
# name after it.

set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1]
GUARD = "src/engine/storage/graph_rule_guard.c"
HOOK = "src/engine/csr/graph_store.c"
bad = []

lit = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
cte = re.compile(r"\bAS\s+(?:(?:NOT\s+)?MATERIALIZED\s+)?\(\s*"
                 r"(INSERT\s+INTO|UPDATE|DELETE\s+FROM|MERGE\s+INTO)\s+(?:ONLY\s+)?(\S+)",
                 re.I | re.S)
name = re.compile(r'(?:(?:%[sI]|plexaridb|"plexaridb")\.)?(pdb_\w+)')


def c_text(raw):
    """A C file's string literals, joined: SQL split over lines reads whole."""
    raw = re.sub(r"/\*.*?\*/", " ", raw, flags=re.S)
    raw = re.sub(r"//[^\n]*", " ", raw)
    return " ".join(m.group(1) for m in lit.finditer(raw))


def sql_text(raw):
    """A SQL file with comments dropped and literals joined: a statement
    built in format() or with || reads as one."""
    raw = re.sub(r"--[^\n]*", " ", raw)
    raw = re.sub(r"/\*.*?\*/", " ", raw, flags=re.S)
    return raw.replace("||", " ").replace("'", " ")


files = [(f, c_text) for f in glob.glob(os.path.join(root, "src/**/*.c"), recursive=True)]
for pat in ("sql/extension/**/*.sql", "sql/modules/**/*.sql"):
    files += [(f, sql_text) for f in glob.glob(os.path.join(root, pat), recursive=True)]

written = {}
for f, read in sorted(files):
    rel = os.path.relpath(f, root)
    # The flat directories beside the layered tree are stale build output.
    if rel.startswith("src/") and rel.split("/")[1] not in ("engine", "services", "query",
                                                           "runtime", "include"):
        continue
    t = read(open(f, encoding="utf-8", errors="replace").read())
    for m in cte.finditer(t):
        target = m.group(2).rstrip("(,;")
        n = name.fullmatch(target)
        if n is None:
            bad.append(f"  {rel}: a data-modifying CTE writes {target!r}, "
                       "which this check cannot read as a pdb_ table")
            continue
        written.setdefault(n.group(1).lower(), set()).add(rel)

guard = open(os.path.join(root, GUARD), encoding="utf-8").read()
m = re.search(r"pdb_rule_refused_tables\[\]\s*=\s*\{(.*?)\};", guard, re.S)
if m is None:
    print(f"check-write-cte-rules: {GUARD} no longer defines pdb_rule_refused_tables")
    sys.exit(1)
listed = set(re.findall(r'"(\w+)"', m.group(1)))

for t in sorted(set(written) - listed):
    bad.append(f"  {t} is written by a data-modifying CTE ({', '.join(sorted(written[t]))}) "
               f"but is not in pdb_rule_refused_tables: a rule on it would break the write")
for t in sorted(listed - set(written)):
    bad.append(f"  pdb_rule_refused_tables lists {t}, which no data-modifying CTE writes: "
               "drop it from the list")

hook = re.sub(r"/\*.*?\*/", " ", open(os.path.join(root, HOOK), encoding="utf-8").read(),
              flags=re.S)
if not re.search(r"classId\s*==\s*RewriteRelationId\s*\)\s*pdb_rule_guard_post_create\s*\(",
                 hook):
    bad.append(f"  {HOOK}: the object access hook no longer hands a new pg_rewrite row "
               "to pdb_rule_guard_post_create")

if bad:
    print("check-write-cte-rules: FAIL")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-write-cte-rules: PASS ({len(written)} tables written through data-modifying "
      "CTEs, each refused a rule)")
PY
