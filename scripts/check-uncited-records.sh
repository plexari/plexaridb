#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-uncited-records.sh -- every benchmark record the tree carries is
# cited by another tracked file.
#
# THE CLASS
#
# A benchmark record or run directory under bench/comparisons/ that
# nothing cites is a measurement no document, work order or code path
# names, kept beside the ones the documentation relies on.
#
# THE RULE
#
# scripts/ci/uncited_records.py, over every tracked file but .internal/ and
# .claude/, prints nothing: a record (a .json or .md directly under
# bench/comparisons/, or a run directory under its results/) is named by a
# file other than itself, to a fixed point.  The docs, the code and the
# specs all count, so a record a work order's report cites as its evidence
# stays.  A new record lands with the document that cites it.  The public
# copy goes further and leaves out what only unshipped files cite
# (build-public-mirror.sh).
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$root"

files="$(mktemp)"
trap 'rm -f "$files"' EXIT
git ls-files | grep -v -e '^\.internal/' -e '^\.claude/' > "$files"
list="$(python3 scripts/ci/uncited_records.py . "$files")" || {
    echo "check-uncited-records: uncited_records.py failed"
    exit 1
}
if [ -n "$list" ]; then
    echo "check-uncited-records: benchmark records nothing in the repository cites:"
    printf '  %s\n' $list
    echo "cite each from the document it supports, or delete it"
    exit 1
fi
echo "check-uncited-records: OK (every benchmark record is cited)"
