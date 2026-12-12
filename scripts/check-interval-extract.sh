#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-interval-extract.sh -- a duration is read whole, not as one field.
#
# THE CLASS
#
# EXTRACT(MILLISECOND FROM <interval>) is the seconds field of the
# interval, fraction included, times 1000: the whole minutes, hours and
# days are dropped.  A duration taken as clock_timestamp() - start and
# read that way reports 2 ms for a call that ran 62.002 seconds.  The
# same holds for MICROSECOND and SECOND.  The timings an algorithm's
# result reports (computeMillis, projectMillis, duration_ms) and the
# benchmark's figures were all read this way.
#
# THE RULE
#
# In the SQL under sql/ (the frozen version scripts aside) and test/, and
# in the C under src/, EXTRACT or date_part of millisecond(s),
# microsecond(s) or second(s) fails when what it reads is a subtraction or
# names an interval.  Read a duration as EXTRACT(EPOCH FROM ...) * 1000
# (or * 1000000).  A field of a timestamp (EXTRACT(SECOND FROM ts)) passes,
# and so does a duration split into its fields: the same operand's
# minutes extracted just before it.

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 -I - "$ROOT" <<'EOF'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
files = [p for p in root.joinpath("sql").rglob("*.sql")
         if "versions" not in p.relative_to(root).parts]
files += list(root.joinpath("test").rglob("*.sql"))
files += list(root.joinpath("src").rglob("*.c"))

field = r"'?(?:millisecond|microsecond|second)s?'?"
call = re.compile(r"\b(?:extract\s*\(\s*" + field + r"\s+from|date_part\s*\(\s*"
                  + field + r"\s*,)", re.I)

findings = []
for path in sorted(files):
    text = path.read_text(errors="replace")
    for m in call.finditer(text):
        # The operand: up to the parenthesis that closes the call.
        depth, i = 1, m.end()
        while i < len(text) and depth > 0:
            if text[i] == "(":
                depth += 1
            elif text[i] == ")":
                depth -= 1
            i += 1
        operand = text[m.end():i - 1]
        # A duration split into its fields reads its minutes beside it.
        near = text[max(0, m.start() - 800):m.start()]
        split = re.search(r"(?:extract\s*\(\s*'?minutes?'?\s+from|date_part\s*\(\s*'minutes?'\s*,)\s*"
                          + re.escape(operand.strip()), near, re.I)
        if split is None and re.search(r"(?<![-'\"])\s-\s|\binterval\b", operand, re.I):
            line = text.count("\n", 0, m.start()) + 1
            findings.append(f"{path.relative_to(root)}:{line}: "
                            f"{' '.join(text[m.start():i].split())[:100]} reads one "
                            "field of a duration")

if findings:
    for f in findings:
        print(f)
    print(f"check-interval-extract: FAIL -- {len(findings)} duration(s) read without "
          "their whole minutes; use EXTRACT(EPOCH FROM ...) * 1000")
    sys.exit(1)
print("check-interval-extract: OK")
EOF
