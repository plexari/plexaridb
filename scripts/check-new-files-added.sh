#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-new-files-added.sh -- the gate sees every file it is about to pass.
#
# THE CLASS
#
# Many rules walk the tree with git ls-files, which lists tracked files.  A new
# file is invisible to all of them until it is added, so a change that adds one
# passes the gate and the same tree fails it the moment it is committed.
#
# WHAT IT CHECKS
#
# No file git does not ignore sits untracked under src/, sql/, test/, scripts/
# or enterprise/.  git add -N records a file without staging it, which
# is all a rule needs.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

new="$(git ls-files --others --exclude-standard -- src sql test scripts enterprise)"
if [ -n "$new" ]; then
    echo "check-new-files-added: rules that list tracked files cannot see these:" >&2
    printf '%s\n' "$new" | sed 's/^/  /' >&2
    echo "Run git add -N on each, then run the gate." >&2
    exit 1
fi
echo "check-new-files-added: OK"
