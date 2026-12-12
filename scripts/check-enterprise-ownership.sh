#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-enterprise-ownership.sh -- the enterprise extension's install script
# creates only what it owns, and changes the community modules' objects
# only through pdb_audit_integrity_attach.
#
# THE CLASS
#
# The community modules (sql/modules/) create ordinary objects that belong
# to no extension, among them the audit log, and pg_dump writes them with
# the database.  An extension script that creates one of them too (a
# fallback CREATE ... IF NOT EXISTS) makes a restore create it twice, once
# in CREATE EXTENSION and once from the dump, and the restore fails.  An
# extension script that changes one of them at install time (a column, an
# index or a trigger added at top level) fails in a restore, where CREATE
# EXTENSION runs before the dump has created the table; and a trigger that
# exists before the dump's rows are copied rewrites them.
#
# THE RULE (enterprise/sql/*.sql)
#
#  1. No enterprise script creates a table, function, sequence, view, type,
#     index or trigger under a name a file under sql/modules creates.
#  2. Statements that change a table a module creates (ALTER TABLE, CREATE
#     INDEX or CREATE TRIGGER on it, COMMENT ON it or its columns) appear
#     only in the body of pdb_audit_integrity_attach
#     (enterprise/sql/420_audit_attach.sql), which the install calls only
#     when the table exists.
#  3. No file under sql/modules names the attach or the chain columns
#     (prev_hash, row_hash): the community module knows nothing of the
#     chain, and only the enterprise extension declares its columns.
#
# Rules 1 and 2 read enterprise/sql and hold where it is; rule 3 reads
# sql/modules and holds in a tree that carries only the core too.
#
# The rule reads the text, by name: a statement built with EXECUTE
# format() passes it.  test/tap/t/071_enterprise_audit_restore.pl
# restores a dump of a database with both extensions under ON_ERROR_STOP
# and catches what the text cannot.  Comments are stripped by "--" to the
# end of the line.  Pass a repository root to check another tree.  Exit 0
# when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, os, re, sys

CREATE = re.compile(
    r"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:UNLOGGED\s+)?"
    r"(TABLE|FUNCTION|PROCEDURE|SEQUENCE|VIEW|MATERIALIZED\s+VIEW|TYPE|(?:UNIQUE\s+)?INDEX|TRIGGER|AGGREGATE)"
    r"\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:CONCURRENTLY\s+)?(?:plexaridb\.)?(\w+)", re.I)
TABLE = re.compile(r"\bCREATE\s+(?:UNLOGGED\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:plexaridb\.)?(\w+)", re.I)


def strip(path):
    return re.sub(r"--[^\n]*", "", open(path, encoding="utf-8").read())


module_names, module_tables = {}, set()
for f in sorted(glob.glob("sql/modules/**/*.sql", recursive=True)):
    t = strip(f)
    for m in CREATE.finditer(t):
        module_names.setdefault(m.group(2).lower(), f)
    module_tables.update(m.group(1).lower() for m in TABLE.finditer(t))

bad = []
ATTACH = re.compile(r"CREATE OR REPLACE FUNCTION pdb_audit_integrity_attach\(\).*?AS \$\$(.*?)\$\$", re.S)
for f in sorted(glob.glob("enterprise/sql/*.sql")):
    t = strip(f)
    for m in CREATE.finditer(t):
        name = m.group(2).lower()
        if name in module_names:
            bad.append(f"{f}: creates {name}, which {module_names[name]} creates; "
                       "the modules' objects belong to no extension")
    # Blank out the attach's body in its own file: what it does is allowed.
    if f == "enterprise/sql/420_audit_attach.sql":
        t = ATTACH.sub(lambda m: m.group(0).replace(m.group(1), " " * len(m.group(1))), t)
    for tab in sorted(module_tables):
        n = re.escape(tab)
        for pat, what in ((rf"\bALTER\s+TABLE\s+(?:ONLY\s+)?(?:IF\s+EXISTS\s+)?(?:plexaridb\.)?{n}\b", "alters"),
                          (rf"\bCREATE\s+(?:UNIQUE\s+)?INDEX\b[^;]*?\bON\s+(?:ONLY\s+)?(?:plexaridb\.)?{n}\b", "indexes"),
                          (rf"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:CONSTRAINT\s+)?TRIGGER\b[^;]*?\bON\s+(?:plexaridb\.)?{n}\b", "adds a trigger to"),
                          (rf"\bCOMMENT\s+ON\s+(?:TABLE|COLUMN)\s+(?:plexaridb\.)?{n}\b", "comments on")):
            for m in re.finditer(pat, t, re.I | re.S):
                line = t.count("\n", 0, m.start()) + 1
                bad.append(f"{f}:{line}: {what} {tab}, which a module creates, outside "
                           "pdb_audit_integrity_attach; a restore runs CREATE EXTENSION before the table exists")

for f in sorted(glob.glob("sql/modules/**/*.sql", recursive=True)):
    t = strip(f)
    for word in ("pdb_audit_integrity_attach", "prev_hash", "row_hash"):
        if re.search(rf"\b{word}\b", t):
            bad.append(f"{f}: names {word}; the hash chain belongs to the enterprise extension")

if bad:
    print("check-enterprise-ownership: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-enterprise-ownership: ok"
      + ("" if os.path.isdir("enterprise/sql")
         else " (no enterprise/sql in this tree: the modules name nothing of the chain)"))
PY
