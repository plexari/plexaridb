#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-error-codes.sh -- pdb_error_codes() lists every code the header
# defines, and no other.
#
# THE CLASS
#
# The error codes a PlexariDB error carries are #defines in
# src/include/pdb_error_codes.h.  pdb_error_codes()
# (sql/modules/utilities/runtime.sql) is the catalog a client reads them
# from, and it is a list typed by hand: a code added to the header and not
# to the list is one a client meets with no entry to look it up by.
#
# THE RULE
#
# The set of "PDB.<Category>.<Name>" strings defined in the header equals
# the set of codes in the function's VALUES list, and each row's category
# is the code's middle part.
#
# scripts/check-rule-teeth.sh proves this check fails on a code dropped
# from the list, a code defined in the header only, and a row under the
# wrong category.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import re, sys

header = open("src/include/pdb_error_codes.h").read()
defined = set(re.findall(r'^#define\s+PDB_ERR_\w+\s+"(PDB\.[A-Za-z]+\.[A-Za-z]+)"', header, re.M))

sql = open("sql/modules/utilities/runtime.sql").read()
m = re.search(r"CREATE OR REPLACE FUNCTION pdb_error_codes\(\).*?\$\$;", sql, re.S)
if not m:
    print("check-error-codes: pdb_error_codes() not found in sql/modules/utilities/runtime.sql")
    sys.exit(1)
rows = re.findall(r"\('(PDB\.([A-Za-z]+)\.[A-Za-z]+)',\s*'([A-Za-z]+)'", m.group(0))
listed = {code for code, _, _ in rows}

bad = []
for code in sorted(defined - listed):
    bad.append(f"{code} is defined in src/include/pdb_error_codes.h but pdb_error_codes() does not list it")
for code in sorted(listed - defined):
    bad.append(f"pdb_error_codes() lists {code}, which src/include/pdb_error_codes.h does not define")
if len(rows) != len(listed):
    bad.append("pdb_error_codes() lists a code more than once")
for code, mid, cat in rows:
    if mid != cat:
        bad.append(f"pdb_error_codes() gives {code} the category {cat}, not {mid}")
if not defined:
    bad.append("no PDB.* code found in src/include/pdb_error_codes.h: the pattern no longer matches")
if bad:
    print("check-error-codes: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-error-codes: OK ({len(defined)} codes, each listed once by pdb_error_codes())")
PY
