#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-expected-no-oids.sh -- an expected file's errors and notices do not
# print an object identifier.
#
# THE CLASS
#
# An object identifier (OID) is assigned when the object is created, from a
# counter the whole cluster shares.  The regress tests clone a template
# database, so a table the extension creates keeps the OID it had when the
# template was built -- on this host, from this build.  An expected file
# that records "relation 984020 is not ..." passes here and fails wherever
# the template was built at another moment of the counter: another host, a
# rebuilt container, another PostgreSQL version.  The failure looks like a
# change in behaviour, and the message never told the reader which
# relation anyway.
#
# THE RULE
#
#   No line of a tracked expected file (test/expected and
#   test/isolation/expected, which hold the enterprise tests' files too)
#   that is an ERROR, WARNING, NOTICE, INFO, LOG, DETAIL, HINT or CONTEXT
#   message -- at the start of the line, or after an isolation session's
#   "s1: " prefix -- prints an OID: an object noun followed by a
#   number of four or more digits ("relation 984020", "function 16402"),
#   "OID 16402", "with OID 16402", or "cache lookup failed for ... 16402".
#   Print the object's name (a regclass, regtype or regprocedure cast, or
#   quote_qualified_identifier in C) instead.
#
#   ALLOWED lists the lines meant to print one, each with its file, a
#   substring of the line and the reason; an entry that matches no line
#   fails, so the list cannot outlive its cases.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

# (file, substring of the message line, why the line prints an OID)
ALLOWED = [
]

files = subprocess.run(
    ["git", "ls-files", "test/expected/*.out", "test/isolation/expected/*.out"],
    capture_output=True, text=True, check=True).stdout.split()
if not files:
    sys.exit("check-expected-no-oids: found no expected files -- have the paths moved?")

message = re.compile(
    r"^(?:[A-Za-z0-9_]+: )?(?:ERROR|WARNING|NOTICE|INFO|LOG|DETAIL|HINT|CONTEXT):")
NOUNS = (r"relation|table|index|view|sequence|type|function|procedure|operator|"
         r"role|schema|namespace|database|tablespace|constraint|trigger|"
         r"collation|extension|class|object|column|policy")
oid = re.compile(
    r"\b(?:" + NOUNS + r")\s+\d{4,}\b"
    r"|\bOID\s+\d{4,}\b"
    r"|\bwith OID\s+\d+"
    r"|\bcache lookup failed for \w+(?: \w+)?\s+\d+",
    re.I)

used = set()
bad = []
for path in files:
    with open(path, encoding="utf-8", errors="replace") as f:
        for n, line in enumerate(f, 1):
            if not message.match(line) or not oid.search(line):
                continue
            hit = next((i for i, (p, sub, _) in enumerate(ALLOWED)
                        if p == path and sub in line), None)
            if hit is not None:
                used.add(hit)
                continue
            bad.append(f"{path}:{n}: {line.rstrip()}")

stale = [f"{p}: {sub!r}" for i, (p, sub, _) in enumerate(ALLOWED) if i not in used]

if bad:
    print("check-expected-no-oids: FAIL -- an expected message prints an object "
          "identifier, which differs wherever the template database was built "
          "at another moment")
    for b in bad:
        print("  " + b)
    print("Print the object's name instead (a regclass, regtype or regprocedure "
          "cast; quote_qualified_identifier in C), or add the line to ALLOWED "
          "with the reason.")
if stale:
    print("check-expected-no-oids: FAIL -- an ALLOWED entry matches no line")
    for s in stale:
        print("  " + s)
if bad or stale:
    sys.exit(1)
print(f"check-expected-no-oids: OK -- {len(files)} expected files, "
      "no message prints an object identifier")
PY
