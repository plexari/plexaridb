#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-regress-locale.sh -- regress databases are created with a fixed
# collation.
#
# THE CLASS
#
# A regress database created with the host's default locale sorts text by
# that locale: an expected file recorded under en_US.UTF-8 (which ignores
# spaces and punctuation) fails on a C.UTF-8 host wherever an ORDER BY, a
# key list or a fingerprint compares text, and the failure looks like a
# change in behaviour.  A line can name the locale and still not deliver
# it: inside a multi-line single-quoted script (bash -c '...') the quotes
# of LOCALE 'C.UTF-8' end and reopen the script's string, the server gets
# LOCALE C.UTF-8 unquoted, and CREATE DATABASE fails on the syntax.
#
# THE RULE
#
#   Every line in the CI workflows, scripts/, test/*.sh and docker-dev.sh
#   that creates contrib_regression, a database named after it (the
#   isolation suite's contrib_regression_iso) or the regress template (createdb, or
#   CREATE DATABASE) names template0 and the locale C.UTF-8, and one
#   inside a single-quoted script holds no single quote (createdb
#   --locale=C.UTF-8 needs none).  The per-test clones of the template
#   inherit it.
#
# The zone is the same kind of thing.  pg_regress runs every test under a
# zone with daylight saving, so a temporal value printed with the session's
# offset changes twice a year with no change to the code: an expected file
# that records -07:00 fails the day the clocks go back.  An expected file
# prints that offset only inside a SET timezone it holds itself, to a zone
# with no daylight saving.
#
# And a timestamp column compared with now() goes through the session's
# zone on the way back: in the hour the clocks repeat, a value stored as
# local time reads as the later of the two and does not equal the now()
# that wrote it, so the test fails for that one hour.  A test compares
# with now()::timestamp, which makes no such trip.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

files = subprocess.run(
    ["git", "ls-files", ".github/workflows/*.yml", "scripts/*.sh", "test/*.sh", "docker-dev.sh"],
    capture_output=True, text=True, check=True).stdout.split()
creates = re.compile(r"(\bcreatedb\b[^\n]*\bcontrib_regression\w*\b"
                     r"|CREATE DATABASE\s+(contrib_regression\w*|\$TEMPLATE)\b)")
# A script passed as one single-quoted argument, opened at a line's end.
# Inside it every quote ends or reopens the string ('\'' is an escaped
# quote and nets nothing), so a line with an odd count closes it.
opens = re.compile(r"\b(?:ba)?sh -c '\s*$")
bad, seen = [], 0
for path in files:
    # This rule's text, and the teeth's mutation of it
    if path in ("scripts/check-regress-locale.sh", "scripts/check-rule-teeth.sh"):
        continue
    block = None
    for n, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        inside = block
        quotes = line.replace("'\\''", "").count("'")
        if block is None and opens.search(line):
            block = n
        elif block is not None and quotes % 2:
            block = None
        if line.lstrip().startswith("#") or not creates.search(line):
            continue
        seen += 1
        if "C.UTF-8" not in line or "template0" not in line:
            bad.append(f"{path}:{n}: {line.strip()}")
        elif inside is not None and quotes:
            bad.append(f"{path}:{n}: {line.strip()}\n"
                       f"    inside the single-quoted script opened at line {inside}: "
                       "its quotes end that string, so the locale arrives unquoted")
if not seen:
    sys.exit("check-regress-locale: found no regress database creation -- has the pattern drifted?")
if bad:
    print("check-regress-locale: FAIL -- a regress database without the fixed locale")
    for b in bad:
        print("  " + b)
    print("Create it from template0 with locale C.UTF-8 (createdb --locale=C.UTF-8 inside a\n"
          "single-quoted script).")
    sys.exit(1)

# The session's offset in an expected file, outside a zone the test pinned.
offset = re.compile(r'"timezone": "[-+]0[78]:00"')
sets = re.compile(r"^SET (timezone|TIME ZONE)\b", re.I)
resets = re.compile(r"^RESET (timezone|TIME ZONE)\b", re.I)
expected = subprocess.run(["git", "ls-files", "test/expected/*.out"],
                          capture_output=True, text=True, check=True).stdout.split()
bad = []
for path in expected:
    pinned = False
    for n, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if sets.match(line):
            pinned = True
        elif resets.match(line):
            pinned = False
        elif not pinned and offset.search(line):
            bad.append(f"{path}:{n}: {line.strip()}")
if bad:
    print("check-regress-locale: FAIL -- an expected file prints the session's offset, "
          "which moves with daylight saving")
    for b in bad:
        print("  " + b)
    print("Pin the zone around the statement: SET timezone = 'Etc/GMT+7'; ... RESET timezone;")
    sys.exit(1)

# A timestamp column read back against now(), through the session's zone.
sources = subprocess.run(["git", "ls-files", "test/sql/*.sql"],
                         capture_output=True, text=True, check=True).stdout.split()
trip = re.compile(r"\bWHERE\b.*\b[a-z_]+_at\s*=\s*now\(\)(?!::timestamp)", re.I)
bad = []
for path in sources:
    for n, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if trip.search(line):
            bad.append(f"{path}:{n}: {line.strip()}")
if bad:
    print("check-regress-locale: FAIL -- a timestamp column compared with now(), "
          "which fails in the hour the clocks repeat")
    for b in bad:
        print("  " + b)
    print("Compare with now()::timestamp.")
    sys.exit(1)
print(f"check-regress-locale: OK ({seen} creations, {len(expected)} expected files hold no session offset, "
      f"{len(sources)} test files compare no timestamp column with now())")
PY
