#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-snapshot-subxip-guard.sh -- a read of a snapshot's subxid array
# honours the overflow flag.
#
# THE CLASS
#
# A Snapshot's subxip[] array is valid only while it is actually present.
# CopySnapshot (snapmgr.c) allocates it only when subxcnt > 0 AND the
# subxids did NOT overflow; an overflowed snapshot keeps subxcnt positive
# but leaves subxip == NULL, because an overflowed snapshot resolves a
# subxid through pg_subtrans and never reads the array.  GetActiveSnapshot()
# hands back such a copy.  Code that copies or compares subxip guarded
# only by `subxcnt > 0` dereferences that NULL and crashes the backend,
# and only under load, since the overflow needs another backend holding
# more than PGPROC_MAX_CACHED_SUBXIDS live subtransactions.  A cache keyed
# by the active snapshot, such as the uniqueness-constraint key-lookup
# cache in graph_constraints.c, is the usual place for such a read.
#
# WHAT IT FLAGS
#
#   A memcpy()/memcmp() line that reads `subxip` without a `suboverflowed`
#   test on that line or the line directly above it (the short-circuit guard
#   that skips the array when it is absent, e.g. `&& !s->suboverflowed` on a
#   copy or `|| s->suboverflowed` on a compare).  The guard must stay
#   adjacent to the read: a `p->suboverflowed == s->suboverflowed` field
#   comparison elsewhere in the expression does not stop the read from
#   running when both snapshots overflowed, so it does not count.  `xip` has
#   no such trap -- CopySnapshot drops it only when xcnt == 0, which
#   `xcnt > 0`/`xcnt == 0` guards already cover -- so this check is about
#   subxip alone.
#
# Exit 0 when clean, 1 with the offending lines otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

bad=""
# Every C source that reads a snapshot's subxip through memcpy/memcmp.
while IFS= read -r file; do
    [ -n "$file" ] || continue
    # Line numbers of memcpy/memcmp calls that mention subxip.
    while IFS=: read -r lineno _; do
        [ -n "$lineno" ] || continue
        start=$((lineno - 1))
        [ "$start" -lt 1 ] && start=1
        # The guard must sit on the read's own line or the one directly above,
        # so it short-circuits the read; a field comparison further up does not.
        if ! sed -n "${start},${lineno}p" "$file" | grep -c 'suboverflowed' >/dev/null; then
            bad="${bad}${file}:${lineno}: $(sed -n "${lineno}p" "$file" | sed 's/^[[:space:]]*//')
"
        fi
    done < <(grep -nE '(memcpy|memcmp)\b.*subxip' "$file" || true)
done < <(git ls-files 'src/**/*.c' 'src/*.c' 2>/dev/null)

if [ -n "$bad" ]; then
    echo "check-snapshot-subxip-guard: a snapshot's subxip is read without a suboverflowed guard."
    echo "An overflowed snapshot (CopySnapshot) leaves subxip NULL though subxcnt > 0;"
    echo "guard the read with '&& !s->suboverflowed' (copy) or '|| s->suboverflowed' (compare):"
    printf '%s' "$bad"
    exit 1
fi
echo "check-snapshot-subxip-guard: every snapshot subxip read honours suboverflowed"
