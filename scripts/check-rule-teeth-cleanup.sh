#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-rule-teeth-cleanup.sh -- check-rule-teeth.sh leaves no copy of the
# tree behind when it is stopped, and removes the copies of runs that are
# gone.
#
# check-rule-teeth.sh copies the tracked tree, with working copies beside
# it, about a gigabyte and a half, into the temporary directory.  A copy
# left by every gate that was cut short filled the root disk.  This check
# runs it in a temporary directory of its own (TMPDIR) and:
#   1. plants the copy of a run that is gone (its .owner names a process
#      that has exited), with its working copies, and the copy of a run
#      that is alive (this shell's id);
#   2. starts check-rule-teeth.sh, waits until its own copy exists, and
#      sends its Python process SIGTERM;
#   3. fails unless the stopped run's copy, its working copies and its
#      .owner are gone, the gone run's copy is gone, and the live run's
#      copy is still there.
set -u
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
cleanup() { rm -rf "${work:?}"; }
trap cleanup EXIT

runner=""
pid=""
# A failure stops the run it started before the directory is removed.
fail() {
    echo "check-rule-teeth-cleanup: FAIL -- $*"
    [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null
    [ -n "$runner" ] && { kill -TERM "$runner" 2>/dev/null; wait "$runner" 2>/dev/null; }
    exit 1
}

# A process id that is gone: a child that has exited and been reaped.
sh -c 'exit 0' &
gone=$!
wait "$gone"
mkdir -p "$work/rule-teeth-gone/x" "$work/rule-teeth-gone.w/1"
echo "$gone" > "$work/rule-teeth-gone.owner"
mkdir -p "$work/rule-teeth-alive"
echo "$$" > "$work/rule-teeth-alive.owner"

TMPDIR="$work" bash "$root/scripts/check-rule-teeth.sh" "$root" > "$work/run.log" 2>&1 &
runner=$!

# Wait for the run's own copy and its owner's id.
for _ in $(seq 1 600); do
    for o in "$work"/rule-teeth-*.owner; do
        case "$o" in
            */rule-teeth-gone.owner|*/rule-teeth-alive.owner) continue ;;
        esac
        [ -f "$o" ] || continue
        pid="$(cat "$o" 2>/dev/null)"
        copy="${o%.owner}"
    done
    [ -n "$pid" ] && break
    if ! kill -0 "$runner" 2>/dev/null; then
        sed 's/^/  /' "$work/run.log"
        fail "check-rule-teeth.sh ended before it made its copy"
    fi
    sleep 0.1
done
[ -n "$pid" ] || fail "check-rule-teeth.sh made no copy in 60 seconds"

[ -d "$work/rule-teeth-gone" ] && fail "the copy of a run that is gone was not removed when a run started"
[ -d "$work/rule-teeth-gone.w" ] && fail "the working copies of a run that is gone were not removed"
[ -d "$work/rule-teeth-alive" ] || fail "the copy of a run that is alive was removed"

kill -TERM "$pid"
wait "$runner"
for left in "$copy" "$copy.w" "$copy.owner"; do
    [ -e "$left" ] && fail "SIGTERM left $(basename "$left") behind"
done
echo "check-rule-teeth-cleanup: OK (a stopped run removes its copy; a run starting removes the copies of runs that are gone and keeps a live run's)"
