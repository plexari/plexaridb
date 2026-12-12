#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-cppcheck-flags-stamp.sh -- lint's cppcheck flags were shown to give
# one answer.
#
# THE CLASS
#
# scripts/ci/lint.sh fails on any cppcheck finding and on any inline
# suppression that matches none.  When cppcheck's answer for one tree
# varies between runs, the lint fails some runs and passes others, and a
# gate fails at random: a finding seen on one run and not the next has
# cost gates their whole run.  Which flags cppcheck runs with (its check
# level, its configurations, its limits) decides how far its analysis
# goes, so a change to them can bring such a finding in.
#
# THE RULE
#
# lint.sh holds CPPCHECK_FLAGS_AGREED, the checksum (md5) of its
# CPPCHECK_FLAGS block as it stood when scripts/ci/cppcheck-determinism.sh
# last found twenty runs, quiet and under load, to agree.  This rule fails
# when the block's checksum differs from the stamp, so a change to the
# flags is not finished until the instrument has run on it.  The
# instrument prints the stamp to copy.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -d "${1:-}" ] && ROOT="$(cd "$1" && pwd)"
LINT="$ROOT/scripts/ci/lint.sh"

block=$(sed -n '/^CPPCHECK_FLAGS="/,/"$/p' "$LINT")
if [ -z "$block" ]; then
    echo "check-cppcheck-flags-stamp: scripts/ci/lint.sh has no CPPCHECK_FLAGS block"
    exit 1
fi
have=$(printf '%s\n' "$block" | md5sum | cut -c1-32)
stamp=$(sed -n 's/^CPPCHECK_FLAGS_AGREED=//p' "$LINT")
if [ "$have" != "$stamp" ]; then
    echo "check-cppcheck-flags-stamp: CPPCHECK_FLAGS changed since cppcheck-determinism.sh last agreed on them"
    echo "  stamp in lint.sh: ${stamp:-none}; the flags now: $have"
    echo "  Run scripts/ci/cppcheck-determinism.sh and scripts/ci/cppcheck-determinism.sh --load,"
    echo "  and copy the stamp it prints into CPPCHECK_FLAGS_AGREED."
    exit 1
fi
echo "check-cppcheck-flags-stamp: OK -- CPPCHECK_FLAGS as cppcheck-determinism.sh agreed on them"
