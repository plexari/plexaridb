#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-sequence-grants.sh -- the extensions grant sequences by name, never
# every sequence of a schema.
#
# THE CLASS
#
# GRANT ... ON ALL SEQUENCES IN SCHEMA plexaridb, run by a role helper,
# reaches every sequence the schema holds when it runs: the audit log's,
# whose ids pdb_audit_next_id() hands out in an order the log relies on,
# and the SERIAL sequences of the snapshot, hook, expiry-policy and
# rate-log tables, which only their owners' functions draw from.  A role
# holding USAGE on them can call nextval directly: it leaves gaps, can run
# an int4 sequence out, and draws an audit id outside the log's own
# function.  ALTER DEFAULT PRIVILEGES ... GRANT ... ON SEQUENCES does the
# same for every sequence made later.
#
# THE RULE
#
# No tracked file the extensions ship (sql/, src/, bolt/, enterprise/sql/,
# enterprise/src/ and the generated install scripts) grants on ALL
# SEQUENCES IN SCHEMA or on SEQUENCES by default privileges.  A role is
# granted the sequences its work draws from, by name: the tenant helper
# (pdb_grant_tenant_access) and the enterprise writer role
# (pdb_graph_rbac_setup) name the node and relationship id sequences.  A
# REVOKE on every sequence of a schema is allowed; it takes nothing away
# that a role should keep.  A statement split over adjacent or
# concatenated string literals is read joined.
#
# The regress tests plexaridb_tenant_isolation and
# plexaridb_enterprise_capabilities list, by has_sequence_privilege, every
# sequence of the schema each role reaches.
#
# Usage: check-sequence-grants.sh [root] [file...] -- the root defaults to
# this checkout; files, when given, are checked in place of the tracked
# ones.  Exit 0 when clean, 1 otherwise.
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ $# -gt 0 ] && [ -d "$1" ]; then root="$1"; shift; fi
files=("$@")
cd "$root" || exit 1

python3 - "${files[@]}" <<'PY'
import re, subprocess, sys

# A GRANT statement, up to its end, that names every sequence of a schema
# or the default privileges on sequences.  "REVOKE GRANT OPTION FOR" is a
# revoke and is skipped below.
GRANT = re.compile(r"\bGRANT\b[^;]*?\bON\s+(?:ALL\s+SEQUENCES\s+IN\s+SCHEMA|SEQUENCES)\b",
                   re.I | re.S)
JOIN = re.compile(r"['\"]\s*(?:\|\|\s*)?['\"]")
REVOKE_BEFORE = re.compile(r"\bREVOKE\s+$", re.I)

files = sys.argv[1:] or subprocess.check_output(
    ["git", "ls-files", "sql", "src", "bolt", "enterprise/sql", "enterprise/src",
     "enterprise/plexaridb_enterprise--0.1.0.sql"], text=True).split()
bad = []
for f in files:
    if not re.search(r"\.(sql|c|h|rs)$", f):
        continue
    try:
        text = open(f, encoding="utf-8", errors="replace").read()
    except (IsADirectoryError, FileNotFoundError):
        continue
    # A statement composed of adjacent or concatenated literals reads as
    # one: each run of quote, whitespace and || between two literals becomes
    # a space, its newlines kept so the line numbers stay the file's.
    text = JOIN.sub(lambda m: "\n" * m.group(0).count("\n") + " ", text)
    for m in GRANT.finditer(text):
        if REVOKE_BEFORE.search(text[max(0, m.start() - 16):m.start()]):
            continue
        ln = text.count("\n", 0, m.start()) + 1
        bad.append(f"{f}:{ln}: a grant on every sequence of a schema; "
                   "grant the sequences the role draws from by name")
if bad:
    print("check-sequence-grants: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-sequence-grants: OK (no grant on every sequence of a schema)")
PY
