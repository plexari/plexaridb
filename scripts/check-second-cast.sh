#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-second-cast.sh -- the seconds field is floored, not cast.
#
# THE CLASS
#
# EXTRACT(SECOND FROM <timestamp or time>) carries the fraction of the
# second, and a cast to an integer rounds: 19.6 becomes 20 and 59.5
# becomes 60.  A Cypher temporal value keeps the whole second and the
# fraction apart (second and nanosecond), so a second taken by the cast
# alone is one too many for half of all instants, and the current time
# read that way reports second 60 once the clock is past the half second
# of a minute's last second.
#
# THE RULE
#
# In the SQL under sql/ (the frozen version scripts aside) and in the C
# under src/, an EXTRACT or date_part of second(s) whose result is cast
# straight to an integer type fails.  Wrap it: FLOOR(EXTRACT(SECOND FROM
# ...))::int.  An EXTRACT of seconds that is not cast (a duration's
# fraction, a comparison) passes.

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 -I - "$ROOT" <<'EOF'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
files = [p for p in root.joinpath("sql").rglob("*.sql")
         if "versions" not in p.relative_to(root).parts]
files += list(root.joinpath("src").rglob("*.c"))

call = re.compile(r"\b(?:extract\s*\(\s*'?seconds?'?\s+from|date_part\s*\(\s*'seconds?'\s*,)",
                  re.I)
cast = re.compile(r"\s*::\s*(?:int[248]?|integer|bigint|smallint)\b", re.I)

findings = []
for path in sorted(files):
    text = path.read_text(errors="replace")
    for m in call.finditer(text):
        # The call ends at the parenthesis that closes it.
        depth, i = 1, m.end()
        while i < len(text) and depth > 0:
            if text[i] == "(":
                depth += 1
            elif text[i] == ")":
                depth -= 1
            i += 1
        if cast.match(text, i):
            line = text.count("\n", 0, m.start()) + 1
            findings.append(f"{path.relative_to(root)}:{line}: "
                            f"{' '.join(text[m.start():i].split())[:90]} is cast to an "
                            "integer, which rounds the fraction up")

if findings:
    for f in findings:
        print(f)
    print(f"check-second-cast: FAIL -- {len(findings)} seconds field(s) rounded; "
          "use FLOOR(EXTRACT(SECOND FROM ...))::int")
    sys.exit(1)
print("check-second-cast: OK")
EOF
