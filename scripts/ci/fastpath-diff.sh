#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# fastpath-diff.sh -- the fast-path differential over the gate's seeds.
#
# Generated Cypher runs at the default switches and with every
# result-preserving switch at its fallback (test/fastpath/switches.txt), in
# a database of its own, over a freshly built store, with writes pending,
# after a rebuild and under each store layout.  Fails on any difference the
# held-out list (test/fastpath/known.txt) does not name.  Arguments pass to
# test/fastpath/fastpath_diff.py (--campaign SECONDS for a long run).
# Before it, the same generator's reads against a topology graph and a copy
# of its tables (test/fastpath/topology_diff.py), which knows no held-out
# list: a difference there is fixed.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# A topology graph's answers against a copy of the same tables
# (topology_diff.py) beside the fast paths against their fallbacks, each in
# databases of its own.  With no arguments (the gate) every state of each
# seed runs in a database of its own, FASTPATH_JOBS at a time (default 12,
# each holding a delta slot while it runs; 1 runs them one after another);
# arguments pass through unchanged.
[ $# -eq 0 ] && set -- --split --jobs "${FASTPATH_JOBS:-12}"
log=$(mktemp)
trap 'rm -f "$log"' EXIT
python3 test/fastpath/topology_diff.py > "$log" 2>&1 &
topo=$!
python3 test/fastpath/fastpath_diff.py "$@"
rc=$?
wait "$topo"
trc=$?
cat "$log"
[ $trc -eq 0 ] || { echo "fastpath-diff: the topology comparison failed (exit $trc)"; exit 1; }
exit $rc
