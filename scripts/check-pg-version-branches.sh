#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-pg-version-branches.sh -- no code branches on a PostgreSQL release
# the build refuses.
#
# THE CLASS
#
# src/include/plexaridb.h stops the build below PostgreSQL 15.  A branch
# that tests PG_VERSION_NUM against an older release is therefore code no
# build compiles: nothing checks it, and its comments describe servers the
# extension never runs on.
#
# THE RULE
#
# In src/ and enterprise/src/, no preprocessor test compares PG_VERSION_NUM
# with 150000 or a lower number (such a test is always true or always
# false), except the guard in plexaridb.h itself.
#
# Teeth: scripts/check-rule-teeth.sh (a branch for PostgreSQL 14).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

hits=$(grep -rnE --include='*.c' --include='*.h' \
         'PG_VERSION_NUM[[:space:]]*(<|<=|>=|>|==|!=)[[:space:]]*(1[0-4][0-9]{4}|150000)([^0-9]|$)' \
         src enterprise/src 2>/dev/null \
       | grep -vE '^src/include/plexaridb\.h:[0-9]+:#if PG_VERSION_NUM < 150000$' || true)
if [ -n "$hits" ]; then
    echo "check-pg-version-branches: a branch for a PostgreSQL release below 15, which the build refuses:"
    echo "$hits" | sed 's/^/  /'
    echo "Keep the code for 15 and later and delete the branch."
    exit 1
fi
echo "check-pg-version-branches: OK (no branch below PostgreSQL 15)"
