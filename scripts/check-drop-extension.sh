#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-drop-extension.sh -- DROP EXTENSION plexaridb runs only in a TAP test,
# against the cluster that test creates itself.
#
# THE CLASS
#
# Dropping the extension takes the database's graph store with it, and with
# CASCADE everything that depends on it: the two sibling extensions, every
# table that names a node.  A test or a CI step that drops it in a shared
# database -- contrib_regression, the dev database, the bench -- destroys
# what the next run, or the operator, relies on, and a regress test that
# drops it can do so for every test after it.
#
# WHAT IT CHECKS
#
# Every tracked file under test/, scripts/ci/ and .github/workflows/ (the
# tests, and the SQL the CI scripts run, inline or by file) is refused if it
# names DROP EXTENSION [IF EXISTS] plexaridb -- the core extension, not its
# siblings -- except a TAP test (test/tap/t/*.pl) that builds its own cluster
# (PostgreSQL::Test::Cluster->new).  A CI step that needs a fresh install
# makes a database of its own and drops that database instead
# (scripts/ci/benchmark.sh, scripts/ci/memleak_check.sh).
#
# The developer and install tooling (the Makefile and the shell scripts at
# the repository root) never runs the drop on its own: a rebuild keeps the
# database's graph, and the one statement that drops it sits in
# docker-dev.sh's extension_reload_sql behind PDB_RESET_EXTENSION=1.
# There, an `echo` line that prints the statement as advice to the operator
# is allowed.
#
# The TAP test test/tap/t/002_crash_recovery.pl tests the store's removal
# on DROP EXTENSION, both rolled back in each subtransaction form and
# committed.
# Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import re, subprocess, sys

DROP = re.compile(r"\bDROP\s+EXTENSION\s+(?:IF\s+EXISTS\s+)?plexaridb(?![A-Za-z0-9_])", re.I)
files = sys.argv[1:] or subprocess.check_output(
    ["git", "ls-files", "test", "scripts/ci", ".github/workflows"], text=True).split()
bad = []
for f in files:
    try:
        text = open(f, encoding="utf-8", errors="replace").read()
    except (IsADirectoryError, FileNotFoundError):
        continue
    if not DROP.search(text):
        continue
    if re.fullmatch(r"test/tap/t/[^/]+\.pl", f) and "PostgreSQL::Test::Cluster->new" in text:
        continue
    for m in DROP.finditer(text):
        ln = text.count("\n", 0, m.start()) + 1
        bad.append(f"{f}:{ln}: DROP EXTENSION plexaridb outside a TAP test's own cluster")

# The tooling: the drop statement itself, not prose that names it.
STMT = re.compile(r"\bDROP\s+EXTENSION\s+(?:IF\s+EXISTS\s+)?plexaridb(?:\s+CASCADE|\s+RESTRICT)?\s*;", re.I)
if not sys.argv[1:]:
    tools = [f for f in subprocess.check_output(["git", "ls-files"], text=True).split()
             if f == "Makefile" or ("/" not in f and f.endswith(".sh"))]
    for f in tools:
        text = open(f, encoding="utf-8", errors="replace").read()
        guarded = None
        if f == "docker-dev.sh":
            g = re.search(r"^extension_reload_sql\(\) \{\n(.*?)^\}", text, re.M | re.S)
            t = g and re.search(r'if \[ "\$\{PDB_RESET_EXTENSION:-\}" = 1 \]; then\n', g.group(1))
            if t:
                rest = g.group(1)[t.end():]
                e = re.search(r"^\s*(?:else|elif|fi)\b", rest, re.M)
                end = t.end() + (e.start() if e else len(rest))
                guarded = (g.start(1) + t.end(), g.start(1) + end)
        for m in STMT.finditer(text):
            ln = text.count("\n", 0, m.start()) + 1
            line = text.splitlines()[ln - 1].lstrip()
            if guarded and guarded[0] <= m.start() < guarded[1]:
                continue
            if line.startswith("echo ") and f != "docker-dev.sh":
                continue
            bad.append(f"{f}:{ln}: tooling drops the extension (keep the graph; opt in with PDB_RESET_EXTENSION=1 in extension_reload_sql)")

if bad:
    print("check-drop-extension: the extension is dropped where a shared database can be in use:")
    for b in bad:
        print("  " + b)
    print("Drop it only in a TAP test against the cluster it creates; a CI step that needs a")
    print("fresh install makes a database of its own and drops that database.")
    sys.exit(1)
print("check-drop-extension: DROP EXTENSION plexaridb runs only in TAP tests against their own clusters")
PY
