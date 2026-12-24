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
# each other.  The command inherits the open file, and so does what it
# starts, except a process whose parent closes inherited files (Python's
# subprocess module does).  The lock is free when the last process with the
# file open has ended, however it ended, so there is no stale lock to remove.
# A run started under the lock finds PDB_HOST_LOCK_HELD set and does not wait
# for itself.
#
# The file stays empty.  It is in a directory every user can write to, so
# nothing is written through its name and nothing is read from it; a waiting
# run asks the kernel which process holds the lock.  Any user who can read
# the file can also hold the lock: it keeps runs apart, it is not a guard
# against another user of the host.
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
    # Set here too: a run that starts itself again through this script does so
    # until it finds the variable.
    export PDB_HOST_LOCK_HELD="$lock"
    exec "$@"
fi

# Readable by every user whatever the umask, so that their runs can wait on
# the same file.  noclobber creates the file or fails, and never follows a
# symbolic link someone left under the name.
[ -e "$lock" ] || (umask 022; set -o noclobber; : > "$lock") 2> /dev/null || true
if [ ! -e "$lock" ]; then
    echo "with-host-lock: cannot create $lock; name a file in a directory this user can write to in PDB_HOST_LOCK" >&2
    exit 1
fi
if [ ! -f "$lock" ] || [ ! -r "$lock" ]; then
    echo "with-host-lock: $lock is not a file this user can read; remove it, or name another in PDB_HOST_LOCK" >&2
    exit 1
fi
exec 9< "$lock"

# The oldest process that holds the lock.  A waiting run has the file open
# too; only an open file that holds a lock shows one in /proc/<pid>/fdinfo.
# Another user's processes cannot be looked into.
holder() {
    local info pid pids=""
    while IFS= read -r info; do
        if [ "${info/fdinfo/fd}" -ef "$lock" ]; then
            pid="${info#/proc/}"
            pids="$pids${pids:+,}${pid%%/*}"
        fi
    done < <(grep -ls '^lock:.*FLOCK' /proc/[0-9]*/fdinfo/* 2> /dev/null || true)
    if [ -n "$pids" ]; then
        info="$(ps -o pid=,lstart=,args= --sort=start_time -p "$pids" 2> /dev/null | sed -n '1p' | cut -c 1-300 || true)"
        read -r pid info <<< "$info" || true
        if [ -n "$pid" ]; then
            echo "process $pid in $(readlink "/proc/$pid/cwd" 2> /dev/null || echo '?'), since $info"
            return
        fi
    fi
    echo "its process is not visible to this user"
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

export PDB_HOST_LOCK_HELD="$lock"
exec "$@"
