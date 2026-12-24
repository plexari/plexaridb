#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-regress-worker-errors.sh -- no regress test expects, from a bare
# statement, an error that only a parallel worker raises.
#
# THE CLASS
#
# PostgreSQL grants a parallel plan the workers that are free when it
# starts, and none when the server is busy; the leader then runs the plan
# alone.  A check that only a worker makes (it cannot read what its leader
# did not hand it) is then never made, the statement answers, and the
# expected ERROR is missing.  Such a test passes on a quiet host and fails
# beside other load, with nothing wrong in the engine.
#
# THE RULE
#
# No file under test/expected/ shows an error whose CONTEXT ends in the line
# "parallel worker", the form a bare statement prints for an error raised in
# a worker.  An error caught in a block and printed as a notice, or printed
# under terse verbosity, is not seen by this check.
# A test of a worker's refusal runs the statement inside a block that tries
# again until a worker has run it, and prints the error as a value or in a
# notice.  The parallel handoff cases of test/sql/plexaridb_graph_store.sql
# show the two forms: pg_temp.ship_cap_case, and a retry with the leader kept
# out of the scan.  Trying the same prepared statement again is not enough
# after the transaction's own graph writes: the server may discard its plan,
# and a plan made after the writes is serial, so no worker ever starts.
# ship_cap_case prepares the statement again before the writes of each
# attempt.
#
# Exit 0 when clean, 1 with the findings otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

found="$(grep -nE '^(CONTEXT:  )?parallel worker$' test/expected/*.out || true)"
if [ -n "$found" ]; then
    echo "check-regress-worker-errors: an expected file holds an error raised in a parallel worker;"
    echo "the statement answers without it when the server grants no worker:"
    printf '%s\n' "$found" | sed 's/^/  /'
    exit 1
fi
echo "check-regress-worker-errors: OK (no expected file depends on a parallel worker being granted)"
