#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-install-no-data-work.sh — CREATE EXTENSION does schema, not data.
#
# WHY THIS EXISTS
#
# A top-level INSERT..SELECT backfill in the install path (one for the
# membership junctions, say) can be idempotent (ON CONFLICT DO NOTHING) and
# still scan every row to insert none, on every bundle re-run at any scale,
# because idempotence by discarding work is correctness, not cheapness.
# Membership repair is an explicit operator action (pdb_scope_backfill()),
# never a side effect of install or upgrade.
#
# The rule: no top-level data-dependent DML in the extension install path.
#   - INSERT INTO ... VALUES ...  is a SEED (constant-size, legitimate:
#     the default graph row, the default property graph)
#   - INSERT INTO ... SELECT, top-level UPDATE, top-level DELETE are DATA
#     WORK: they scale with table contents and belong in operator functions
# Function bodies are indented in this tree; top-level statements start at
# column 0, which is what makes this checkable by text.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail=0
for f in sql/extension/*.sql; do
    # A column-0 INSERT whose statement (to its semicolon) contains SELECT,
    # or any column-0 UPDATE/DELETE.
    hits=$(awk '
        /^(UPDATE|DELETE) /            { print FILENAME": "FNR": "$0; next }
        /^INSERT INTO /                { stmt=$0; ln=FNR; grab=1 }
        grab && !/^INSERT INTO /       { stmt=stmt" "$0 }
        grab && /;/                    { if (stmt ~ /SELECT/) print FILENAME": "ln": "substr(stmt,1,100); grab=0 }
    ' "$f" || true)
    if [ -n "$hits" ]; then
        echo "$hits"
        fail=1
    fi
done

if [ "$fail" -ne 0 ]; then
    echo
    echo "check-install-no-data-work: top-level data-dependent DML in the"
    echo "install path. Seeds (INSERT..VALUES) are fine; INSERT..SELECT /"
    echo "UPDATE / DELETE scale with the data and belong in an operator"
    echo "function (see pdb_scope_backfill)."
else
    echo "check-install-no-data-work: OK (install path does schema, not data)"
fi
exit "$fail"
