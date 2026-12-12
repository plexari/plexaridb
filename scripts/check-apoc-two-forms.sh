#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-apoc-two-forms.sh -- an APOC function written twice answers once.
#
# THE CLASS
#
# The Cypher evaluator answers some apoc.* calls in C (cypher_func.c), and
# each of those also has a SQL function of the same name.  Written apart,
# the two drift: an initcap-based apoc_text_capitalize lowercases the rest
# of every word where the C form, as APOC does, upper-cases the first
# character only; a regexGroups that leaves out each match's whole text; a
# sort that orders strings by the database's locale where the C form orders
# them by code point.
#
# THE RULE
#
#  1. Every apoc.* name the evaluator tests (strcmp(lower, "apoc...")) whose
#     SQL twin (lowercased, dots to underscores) is in
#     sql/generated/extension_functions.txt has a case in
#     test/sql/plexaridb_apoc.sql's two_forms table, or is listed in
#     DIFFERENT below with its reason.
#  2. The section compares the two answers (same_in_sql), so a divergence
#     shows in the expected output.
#  3. A DIFFERENT entry names a pair that still exists.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

DIFFERENT = {
    "apoc.create.uuid": "random: no two calls agree",
}

CF = "src/query/cypher/cypher_func.c"
INV = "sql/generated/extension_functions.txt"
TEST = "test/sql/plexaridb_apoc.sql"
cf = re.sub(r"/\*.*?\*/", " ", open(CF, encoding="utf-8").read(), flags=re.S)
c_names = set(re.findall(r'strcmp\s*\(\s*lower\s*,\s*"(apoc\.[A-Za-z0-9_.]+)"\s*\)', cf))
sql_names = {line.split("(", 1)[0].strip()
             for line in open(INV, encoding="utf-8") if line.strip()}
pairs = {n for n in c_names if n.lower().replace(".", "_") in sql_names}

bad = []
if len(pairs) < 30:
    bad.append(f"found {len(pairs)} APOC functions with both forms; expected at least 30 "
               "(a moved file? update this check)")

t = open(TEST, encoding="utf-8").read()
start = t.find("-- An APOC function the Cypher evaluator holds answers as its SQL function does")
end = t.find("DROP TABLE two_forms;", start)
section = t[start:end] if start >= 0 and end > start else ""
if not section:
    bad.append(f"{TEST}: no two-forms section (\"An APOC function the Cypher evaluator holds ...\")")
elif "same_in_sql" not in section or "pg_temp.two_forms_sql" not in section:
    bad.append(f"{TEST}: the two-forms section must compare the two answers (same_in_sql)")
cased = {m.lower() for m in re.findall(r"\(\s*'(apoc\.[A-Za-z0-9_.]+)'\s*,", section)}

for n in sorted(pairs):
    if n.lower() not in cased and n not in DIFFERENT:
        bad.append(f"{n}: written in C and in SQL, with no case in {TEST}'s two_forms table; "
                   "add one, or list it in DIFFERENT with its reason")
for n in sorted(DIFFERENT):
    if n not in pairs:
        bad.append(f"DIFFERENT names {n}, which is no longer written twice (update this check)")
    elif n.lower() in cased:
        bad.append(f"DIFFERENT names {n}, which has a case: take it off the list")

if bad:
    print("check-apoc-two-forms: an APOC function's two forms can answer apart:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-apoc-two-forms: ok ({len(pairs)} functions written twice, "
      f"{len(pairs) - len(DIFFERENT)} compared)")
PY
