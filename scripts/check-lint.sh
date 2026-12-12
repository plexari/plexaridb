#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-lint.sh -- the gate runs scripts/ci/lint.sh.
#
# THE CLASS
#
# scripts/ci/lint.sh holds checks no scripts/check-*.sh rule holds: header
# guards, comment smells, cppcheck, pgspot, SQL duplicate definitions and
# the license header on every tracked source file.  The gate runs every
# check-*.sh rule but no step named lint.sh, so a file without a license
# header passed the full gate and failed lint.sh on main afterwards.
#
# THE RULE
#
# This rule runs lint.sh, and its exit code is lint.sh's.  lint.sh prints a
# "lint-note:" line for each check it could not run (a tool not installed)
# and for the count of cppcheck's findings (any one fails); in a gate run each
# such line goes to the gate's verdicts as "note lint <text>", and the gate
# prints the notes in its summary, so a skipped check or a new finding is
# seen there and not only in this rule's log.  scripts/check-ci-in-gate.sh
# holds every scripts/ci/*.sh to being run by the gate or exempted with a
# reason, so a check script the gate leaves out fails the gate.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

out="$(mktemp)"
trap 'rm -f "$out"' EXIT
bash scripts/ci/lint.sh 2>&1 | tee "$out"
rc=${PIPESTATUS[0]}

if [ -n "${GATE_VERDICTS:-}" ]; then
    sed -n 's/^lint-note: /note lint /p' "$out" >> "$GATE_VERDICTS"
fi
if [ "$rc" -ne 0 ]; then
    echo "check-lint: scripts/ci/lint.sh failed (exit $rc), see above"
fi
exit "$rc"
