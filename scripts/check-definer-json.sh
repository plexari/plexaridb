#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-definer-json.sh -- a function that runs as its owner never converts a
# value through a cast another role could have written.
#
# THE CLASS
#
# to_jsonb, to_json, row_to_json and the json builders call a cast to json
# when the value's type has one, and any role that owns a type may create a
# cast for it (CREATE CAST ... WITH FUNCTION).  Inside a SECURITY DEFINER
# function that cast runs as the function's owner -- for the extension, the
# superuser who installed it.  A change-log trigger of a mapped graph
# (a graph registered over the caller's own tables) that converted each
# row this way would let the owner of a column's type run code as
# superuser on any write to the table, by anyone.
#
# THE RULE
#
#   - No SECURITY DEFINER function in sql/extension or sql/modules calls a json
#     conversion (to_json[b], row_to_json, json[b]_build_*, json[b]_agg,
#     json[b]_object_agg, ::json[b]), unless EXEMPT lists it with why its
#     values cannot be of a type another role owns.
#   - The change-log triggers build their keys only through
#     _pdb_vchange_key_expr, and that builder formats a type that is not
#     built in (oid >= 16384, after every level of domain) by its output function,
#     which only a superuser can write.
#
# The regress test plexaridb_mapped_graph tests the behavior in its cast
# section: it creates a role's type with a cast to json and a registered
# table using it, and checks that writes log their keys and never run the
# cast.

set -euo pipefail
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT" <<'PY'
import glob
import re
import sys

root = sys.argv[1]
EXEMPT = {}
JSON = re.compile(r'\b(to_jsonb?|row_to_json|jsonb?_build_\w+|jsonb?_agg|jsonb?_object_agg)\s*\(|::jsonb?\b',
                  re.I)
FUNC = re.compile(r'CREATE OR REPLACE FUNCTION\s+([\w.]+)\s*\((.*?)\$(\w*)\$(.*?)\$\3\$', re.S | re.I)

errors = []
seen = set()
bodies = {}
files = sorted(glob.glob(f"{root}/sql/extension/*.sql") + glob.glob(f"{root}/sql/modules/*.sql"))
for full in files:
    path = full[len(root) + 1:]
    src = open(full, encoding="utf-8").read()
    # A function written in C has no body here; left in, its definition
    # would be read as far as the next function's body.  Its lines stay, so
    # the line numbers reported hold.
    src = re.sub(r"CREATE OR REPLACE FUNCTION[^;$]*?AS\s+'(?:MODULE_PATHNAME|\$libdir/plexaridb)'[^;]*;",
                 lambda m: "\n" * m.group(0).count("\n"), src)
    for m in FUNC.finditer(src):
        name, head, body = m.group(1).split(".")[-1], m.group(2), m.group(4)
        bodies[name] = body
        if "SECURITY DEFINER" not in head.upper():
            continue
        hit = JSON.search(body)
        if hit:
            seen.add(name)
            if name not in EXEMPT:
                line = src.count("\n", 0, m.start()) + 1
                errors.append(f"{path}:{line}: {name} runs as its owner and calls "
                              f"{hit.group(0).strip()}, which runs a cast to json the value's "
                              "type's owner may have written")
for name in EXEMPT:
    if name not in seen:
        errors.append(f"EXEMPT names {name}, which no longer converts to json")

for trig in ("_pdb_vchange_stmt_insert_rows", "_pdb_vchange_stmt_delete_rows", "_pdb_vchange_stmt_update_rows"):
    body = bodies.get(trig)
    if body is None:
        errors.append(f"{trig} not found")
    elif "_pdb_vchange_key_expr(" not in body:
        errors.append(f"{trig} does not build its key through _pdb_vchange_key_expr")
    elif re.search(r'::\s*text\b|\bformat\(\s*\'%s\'', body.replace("%%s", "")):
        errors.append(f"{trig} converts a row's value itself; build it through _pdb_vchange_key_expr")

kx = bodies.get("_pdb_vchange_key_expr", "")
if not kx:
    errors.append("_pdb_vchange_key_expr not found")
else:
    if not re.search(r'v_type\s*<\s*16384', kx):
        errors.append("_pdb_vchange_key_expr does not keep to_jsonb to built-in types (oid < 16384)")
    if not re.search(r'WHILE\b[^;]*typbasetype.*?END LOOP', kx, re.S):
        errors.append("_pdb_vchange_key_expr does not resolve a domain to its base type "
                      "through every level of domain")
    if "format(''%%s''" not in kx:
        errors.append("_pdb_vchange_key_expr does not format another type by its output function")

if errors:
    print("check-definer-json: FAIL")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print(f"check-definer-json: OK ({len(files)} files; no definer converts to json)")
PY
