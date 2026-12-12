#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-json-pointer.sh -- every JSON Pointer is read by the one decoder and
# written by the one encoder.
#
# THE CLASS
#
# A JSON Pointer (RFC 6901) escapes "/" in a key as "~1" and "~" as "~0".
# Code that splits a path on "/" after trimming its leading slashes, or
# writes a pointer as '/' || key, skips that escaping: a replace at /a~1b
# would write a new key "a~1b" and leave "a/b" alone, a diff of the key
# "a/b" would emit /a/b (the nested a.b), "" and "/" would both become the
# empty path, and a missing target would be a silent no-op.
#
# WHAT IT FLAGS (sql/extension/, sql/modules/)
#
#  1. the decoder or the encoder gone, or reading the escapes in the wrong
#     order: pdb_json_pointer_decode reads "~1" before "~0";
#     pdb_json_pointer_encode writes "~" before "/".
#  2. a pointer split by hand: trim(LEADING '/' ...), ltrim(..., '/') or
#     string_to_array(..., '/') anywhere in the SQL.
#  3. in a function that reads or builds a JSON Patch operation (one naming
#     'op'), a 'path' or 'from' read not decoded by pdb_json_pointer_decode,
#     or a 'path' built from anything but pdb_json_pointer_encode or ''.
#  4. pdb_node_patch writing without apoc__crm_apply_props (the value
#     check, the top-level null removal, the engine keys refused).
#
# test/sql/plexaridb_edge_cases.sql ("JSON Pointer (RFC 6901) and JSON
# Patch (RFC 6902)") runs RFC 6901's and RFC 6902's examples, round trips
# of keys holding "/" and "~", and pdb_node_patch's refusals.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re

def strip(t):
    return re.sub(r"--[^\n]*", "", t)

def functions(t):
    for m in re.finditer(r"CREATE OR REPLACE FUNCTION\s+(\w+)\s*\(", t):
        end = t.find("LANGUAGE", m.end())
        yield m.group(1), m.start(), t[m.start():end if end > 0 else len(t)]

files = sorted(glob.glob("sql/extension/[0-9]*.sql") +
               glob.glob("sql/modules/**/*.sql", recursive=True))
bad = []
defs = {}
for path in files:
    t = strip(open(path, encoding="utf-8", errors="replace").read())
    def line(pos):
        return t.count("\n", 0, pos) + 1
    for m in re.finditer(r"trim\s*\(\s*LEADING\s+'/'|ltrim\s*\([^;]*?,\s*'/'\s*\)|"
                         r"string_to_array\s*\([^;]*?,\s*'/'\s*\)", t, re.I):
        bad.append(f"{path}:{line(m.start())}: a pointer split by hand -- "
                   "use pdb_json_pointer_decode")
    for name, pos, body in functions(t):
        defs.setdefault(name, body)
        if not re.search(r"'op'", body):
            continue
        for m in re.finditer(r"->>\s*'(path|from)'", body):
            before = body[max(0, m.start() - 60):m.start()]
            if not re.search(r"pdb_json_pointer_decode\s*\(\s*\w+\s*$", before):
                bad.append(f"{path}:{line(pos + m.start())}: {name}: a JSON Patch "
                           f"'{m.group(1)}' read without pdb_json_pointer_decode")
        for m in re.finditer(r"'path'\s*,\s*", body):
            rest = body[m.end():m.end() + 40]
            if not (rest.startswith("pdb_json_pointer_encode(") or rest.startswith("''")):
                bad.append(f"{path}:{line(pos + m.start())}: {name}: a JSON Patch path "
                           "built without pdb_json_pointer_encode")

dec = defs.get("pdb_json_pointer_decode", "")
if not re.search(r"replace\s*\(\s*replace\s*\(\s*\w+\s*,\s*'~1'\s*,\s*'/'\s*\)\s*,\s*'~0'\s*,\s*'~'\s*\)", dec):
    bad.append("pdb_json_pointer_decode: missing, or not reading ~1 before ~0")
enc = defs.get("pdb_json_pointer_encode", "")
if not re.search(r"replace\s*\(\s*replace\s*\(\s*\w+\s*,\s*'~'\s*,\s*'~0'\s*\)\s*,\s*'/'\s*,\s*'~1'\s*\)", enc):
    bad.append("pdb_json_pointer_encode: missing, or not writing ~ before /")
npatch = defs.get("pdb_node_patch", "")
if "apoc__crm_apply_props(" not in npatch:
    bad.append("pdb_node_patch: writes without apoc__crm_apply_props")
for name in ("pdb_json_patch", "pdb_json_diff"):
    if name not in defs:
        bad.append(f"{name}: not found -- name its successor here")

if bad:
    print("check-json-pointer: a JSON Pointer read or written by hand:")
    for b in bad:
        print("  " + b)
    raise SystemExit(1)
print("OK -- every JSON Pointer goes through pdb_json_pointer_decode / pdb_json_pointer_encode")
PY
