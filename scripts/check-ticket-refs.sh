#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-ticket-refs.sh — text a user reads carries no work-order numbers.
#
# THE CLASS
#
# Ticket numbers belong in commit messages (CLAUDE.md).  In text the
# engine hands to users they read as noise at best and as stale history at
# worst: a GUC description in pg_settings that names the work order before
# which a default differed, an errhint that says a feature is dark until a
# plan step of some work order, a function COMMENT ending in a "(WO-NN)"
# tag, which obj_description and \df+ show.  A reader cannot resolve them,
# and nothing keeps them true.
#
# WHAT IT FLAGS
#
#   - a C string literal under src/ holding WO-<digits> (GUC descriptions,
#     ereport/elog messages and hints: every literal is a candidate for
#     text a user reads; comment lines are skipped)
#   - WO-<digits> inside a COMMENT ON ... IS '...' body under
#     sql/extension and sql/modules (the generated bundle follows them)
#
#   - a RISE in the count of comment-hygiene findings in tracked source
#     (scripts/check_comment_hygiene.py: a comment naming an internal id,
#     narrating past code, or asserting a measured speed; a line of the
#     Markdown the public copy ships naming an internal id or linking into
#     .internal/ or a path the public copy drops; a path of the
#     specs tree or one named by work order that the public copy would
#     carry), against
#     scripts/ci/ticket-refs-baseline.txt.  The count may only fall: a
#     change that removes some lowers the baseline in the same commit, and
#     at 0 any new one fails.
#
# KNOWN LIMITS: a literal split so the number straddles two pieces is not
# seen.  The ratchet counts; it does not say which comment is new (git
# diff does).
#
# Exit 0 when clean, 1 with the offending lines otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0

c_hits=$(grep -rnE '"[^"]*WO-[0-9]+[^"]*"' src --include='*.c' --include='*.h' \
            | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(\*|/\*|//)' || true)
if [ -n "$c_hits" ]; then
    echo "check-ticket-refs: a work-order number in a C string a user can read:"
    echo "$c_hits"
    fail=1
fi

sql_hits=$(find sql/extension sql/modules -name '*.sql' -not -path '*/versions/*' -print0 \
    | xargs -0 python3 -c '
import re, sys
pat = re.compile(r"COMMENT ON [^;]*?\bIS\s+((?:E?\x27(?:[^\x27]|\x27\x27)*\x27\s*)+);", re.S)
for f in sys.argv[1:]:
    t = open(f, encoding="utf-8", errors="replace").read()
    for m in pat.finditer(t):
        for r in re.finditer(r"WO-\d+", m.group(1)):
            line = t[:m.start(1) + r.start()].count("\n") + 1
            print(f"{f}:{line}: {r.group(0)}")
')
if [ -n "$sql_hits" ]; then
    echo "check-ticket-refs: a work-order number in a COMMENT a user can read:"
    echo "$sql_hits"
    fail=1
fi

baseline_file=scripts/ci/ticket-refs-baseline.txt
baseline=$(grep -v '^#' "$baseline_file" | tr -dc '0-9')
count=$(python3 scripts/check_comment_hygiene.py --count)
if [ "$count" -gt "$baseline" ]; then
    echo "check-ticket-refs: $count comment-hygiene findings, more than the baseline"
    echo "of $baseline ($baseline_file).  The new ones:"
    python3 scripts/check_comment_hygiene.py $(git diff --name-only HEAD 2>/dev/null) | sed -n '1,20p'
    fail=1
elif [ "$count" -lt "$baseline" ]; then
    echo "check-ticket-refs: $count comment-hygiene findings, fewer than the"
    echo "baseline of $baseline: lower $baseline_file to $count in this commit."
    fail=1
fi

if [ "$fail" -ne 0 ]; then
    echo
    echo "Say what the code or the object does, not which work order made it, how"
    echo "it used to be, or how fast it ran; those belong in the commit message."
    exit 1
fi
echo "check-ticket-refs: no work-order number in text a user reads; $count comment-hygiene findings, at the baseline"
