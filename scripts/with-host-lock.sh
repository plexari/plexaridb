#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# with-host-lock.sh -- run a command while no other long run is on this host.
#
#   scripts/with-host-lock.sh <command> [argument]...
#
# The gate (./docker-dev.sh check), the build matrix and the upgrade matrix
# each load the whole host.  Two at once, from two checkouts or two
# containers, slow each other until tests that wait for a lock, a worker or
# a time limit fail with nothing wrong in the change.  Each of the three
# starts itself again through this script, so the second waits until the
# first has ended.  Wrap a command that runs several of them to keep the
# host for all of them:
#
#   scripts/with-host-lock.sh sh -c './docker-dev.sh check && bash scripts/ci/build-matrix.sh'
#
# The lock is flock(2) on one file for the whole host, PDB_HOST_LOCK
# (default /tmp/pdb_gate.lock); runs given different files do not wait for
# each other.  The command and everything it starts on the host inherit the
# open file, so the lock is free when the last of them has ended, however it
# ended, and there is no stale lock to remove.  A run started under the lock
# finds PDB_HOST_LOCK_HELD set and does not wait for itself.
#
# Without the flock program (macOS has none) the command runs unlocked,
# with a note saying so.

set -euo pipefail

if [ $# -eq 0 ]; then
    echo "usage: $0 <command> [argument]..." >&2
    exit 2
fi

lock="${PDB_HOST_LOCK:-/tmp/pdb_gate.lock}"

if [ "${PDB_HOST_LOCK_HELD:-}" = "$lock" ]; then
    exec "$@"
fi
if ! command -v flock > /dev/null; then
    echo "with-host-lock: no flock program here; running without the host lock" >&2
    exec "$@"
fi

# Opened for reading, so that a file another user made serves as well.
[ -e "$lock" ] || : >> "$lock"
exec 9< "$lock"

# What the holder wrote about itself, and whether its process still runs.
holder() {
    local text pid
    text="$(cat "$lock" 2> /dev/null || true)"
    pid="${text#process }"
    pid="${pid%%[!0-9]*}"
    echo "${text:-a run that left no description}"
    if [ -n "$pid" ] && [ ! -d "/proc/$pid" ]; then
        echo "with-host-lock: that process has ended; one it started still runs (fuser -v $lock)"
    fi
}

if ! flock -n 9; then
    echo "with-host-lock: waiting for another run on this host: $(holder)" >&2
    while true; do
        rc=0
        flock -w 600 9 || rc=$?
        [ "$rc" -ne 0 ] || break
        # 1 is the wait's end; anything else would repeat at once, forever.
        if [ "$rc" -ne 1 ]; then
            echo "with-host-lock: flock failed on $lock (exit $rc)" >&2
            exit 1
        fi
        echo "with-host-lock: still waiting, $((SECONDS / 60)) minutes so far: $(holder)" >&2
    done
    echo "with-host-lock: the host is free after $SECONDS seconds" >&2
fi

# For whoever waits next.  Another user's file cannot be written: the lock
# still holds, and the description is then of an earlier run.
{ printf 'process %s, since %s, in %s: %s\n' \
    "$$" "$(date -u +%Y-%m-%dT%H:%MZ)" "$PWD" "$*" > "$lock"; } 2> /dev/null || true

export PDB_HOST_LOCK_HELD="$lock"
exec "$@"
