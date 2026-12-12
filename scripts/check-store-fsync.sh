#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-fsync.sh -- C code syncs a file through pg_fsync, never fsync.
#
# THE CLASS
#
# The server's fsync setting reaches a sync only through pg_fsync.  A raw
# fsync() does the disk flush whatever the operator chose, so a commit that
# runs one costs a device flush under fsync=off, and a benchmark or a load
# with durability switched off still pays for it.  The store's journal is
# flushed at commit, so a raw fsync() there would cost every commit a
# device flush.
#
# WHAT IT CHECKS
#
# No tracked C file or header under src/ calls fsync() directly.  Comments
# are not read as calls.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

hits=$(git grep -nE '(^|[^_[:alnum:]])fsync\(' -- 'src/*.c' 'src/*.h' |
       grep -vE '^[^:]+:[0-9]+:[[:space:]]*(/\*|\*|//)' || true)

if [ -n "$hits" ]; then
    echo "check-store-fsync: a raw fsync() ignores the server's fsync setting:"
    echo "$hits" | sed 's/^/  /'
    echo "Call pg_fsync() instead."
    exit 1
fi
echo "check-store-fsync: every sync under src/ goes through pg_fsync"
