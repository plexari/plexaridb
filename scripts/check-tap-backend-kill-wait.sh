#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-tap-backend-kill-wait.sh -- a TAP test that kills one backend
# waits for the restart to begin.
#
# THE CLASS
#
# A test that sends SIGKILL to one backend relies on the postmaster to
# restart every process and recover.  The postmaster takes a moment to
# notice the death, and until it does the server still answers.  A test
# that only polls with a query until one succeeds can therefore go on
# before the restart has begun, and its next statement then meets a
# server in recovery: the test fails now and then, on a loaded host, with
# nothing wrong in the server.
#
# THE RULE
#
# In test/tap/t, a line that sends KILL to a process is followed within
# a few lines by a wait for the server's log (wait_for_log), which is how
# a test learns that the restart has begun -- or the test stops the whole
# server itself beside it (kill9, just before or after), where nothing is
# left to answer early.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

rc=0
n=0
for f in test/tap/t/*.pl; do
    while IFS=: read -r line _; do
        n=$((n + 1))
        from=$((line > 3 ? line - 3 : 1))
        near=$(sed -n "${from},$((line + 8))p" "$f")
        if ! grep -qE 'wait_for_log\(|->kill9' <<< "$near"; then
            echo "check-tap-backend-kill-wait: $f:$line kills a process and does not wait for the restart in the server's log (wait_for_log)"
            rc=1
        fi
    done < <(grep -nE "^[^#]*\bkill[ (]+'KILL'" "$f")
done
[ $rc -eq 0 ] && echo "check-tap-backend-kill-wait: ok ($n kills of one process, each beside a wait for the restart or a stop of the server)"
exit $rc
