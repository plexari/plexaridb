#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-bench-records.sh -- every benchmark table on the docs site is made
# from a record git tracks.
#
# THE CLASS
#
# docs/scripts/generate-bench-tables.mjs writes a page's benchmark tables from
# the record each "<!-- bench-table: <kind> <record> -->" marker names, under
# bench/comparisons/.  Raw runs (bench/comparisons/results/) are ignored by
# git and exist only in the checkout where they were made, so a marker naming
# one builds there and nowhere else: not in a fresh clone, a lane worktree or
# the public mirror.
#
# THE RULE
#
# Every marker in docs/src/content/docs names a path that git tracks under
# bench/comparisons/ (git ls-files --error-unmatch).

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0
n=0
while IFS=: read -r page line record; do
    n=$((n + 1))
    if ! git ls-files --error-unmatch "bench/comparisons/$record" >/dev/null 2>&1; then
        echo "check-bench-records: $page:$line names the record $record, which git does not track" \
             "under bench/comparisons/ (commit a dated record; raw runs under results/ are not tracked)"
        fail=1
    fi
done < <(grep -rnoP '<!-- bench-table: \S+ \K\S+' docs/src/content/docs --include='*.md' || true)

if [ "$fail" -ne 0 ]; then
    exit 1
fi
echo "check-bench-records: OK ($n tables, each from a tracked record)"
