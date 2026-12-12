#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-audit-trigger-key.sh -- the audit trigger writes through a table of
# any shape.
#
# THE CLASS
#
# PL/pgSQL resolves a record's field at run time, so a trigger function that
# reads NEW.id or OLD.id raises on a table with no column named id --
# pdb_nodes, the edge tables, any table keyed by another name -- and every
# audited write to such a table fails.
#
# THE RULE (sql/modules/utilities/audit.sql)
#
#  1. pdb_audit_trigger_func names no field of NEW or OLD: it reads the row
#     whole (to_jsonb) and takes the key from it by the trigger's arguments.
#  2. pdb_enable_audit passes the key's columns as the trigger's arguments.
#
# plexaridb_cypher_hardening audits each kind of table and writes through
# it.  Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

F = "sql/modules/utilities/audit.sql"
t = re.sub(r"--[^\n]*", "", open(F, encoding="utf-8").read())


def body(name):
    m = re.search(r"CREATE OR REPLACE FUNCTION " + name + r"\(.*?AS \$\$(.*?)\$\$", t, re.S)
    return m.group(1) if m else None


bad = []
trig = body("pdb_audit_trigger_func")
if trig is None:
    bad.append(f"{F}: pdb_audit_trigger_func is gone")
else:
    fields = re.findall(r"\b(?:NEW|OLD)\.\w+", trig)
    if fields:
        bad.append(f"{F}: pdb_audit_trigger_func reads {', '.join(sorted(set(fields)))}: a table "
                   "without that column fails every audited write; read the row with to_jsonb")
    if "TG_ARGV" not in trig:
        bad.append(f"{F}: pdb_audit_trigger_func must take the row's key from its arguments")
en = body("pdb_enable_audit")
if en is None or "pdb_audit_trigger_func(%s)" not in en or "quote_literal(v_key::text)" not in en:
    bad.append(f"{F}: pdb_enable_audit must pass the key's columns to the trigger")

if bad:
    print("check-audit-trigger-key: an audited table can refuse its writes:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-audit-trigger-key: ok")
PY
