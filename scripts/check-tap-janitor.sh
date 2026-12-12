#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-tap-janitor.sh -- a TAP test that builds the graph store itself
# turns the janitor off.
#
# The janitor rebuilds a database's store on its own (on overflow, and
# once the pending entries reach a floor and the base's own size).  A
# test that calls pdb_graph_store_build() beside it can find a build in
# progress: its own is skipped with a NOTICE, and safe_psql fails on
# anything written to stderr, so the test fails only now and then, under
# load.  The janitor's own behaviour is the subject of
# test/tap/t/021_janitor_follows_store.pl, 017_segmented_read.pl and
# 044_janitor_builds_index.pl; every
# other test that builds sets plexaridb.csr_janitor_enabled = off on its
# cluster.
set -euo pipefail
cd "${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - <<'PY'
import glob, re, sys

# tests whose subject includes the janitor: 021 (it follows the store),
# 017 (it auto-folds into segments and escalates to a full build at the cap)
# and 044 (it builds a declared index)
JANITOR_TESTS = {"test/tap/t/021_janitor_follows_store.pl",
                 "test/tap/t/017_segmented_read.pl",
                 "test/tap/t/044_janitor_builds_index.pl"}
bad = []
n = 0
for f in sorted(glob.glob("test/tap/t/*.pl")):
    if f in JANITOR_TESTS:
        continue
    s = re.sub(r"(?m)^\s*#.*$", "", open(f, encoding="utf-8").read())
    if not re.search(r"\bpdb_graph_store_build\s*\(", s):
        continue
    n += 1
    if not re.search(r"plexaridb\.csr_janitor_enabled\s*=\s*off", s):
        bad.append(f)
if n < 5:
    print(f"check-tap-janitor: only {n} TAP tests build the store; the glob or the pattern broke")
    sys.exit(1)
if bad:
    print("check-tap-janitor: a TAP test builds the store with the janitor on:")
    for f in bad:
        print(f"  {f}: add $node->append_conf('postgresql.conf', "
              "\"plexaridb.csr_janitor_enabled = off\") (the janitor is 021's subject)")
    sys.exit(1)
print(f"check-tap-janitor: OK ({n} TAP tests build the store, each with the janitor off)")
PY
