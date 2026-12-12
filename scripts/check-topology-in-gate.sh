#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-topology-in-gate.sh -- the gate's TCK run and its fast-path
# differential both run with a topology graph registered.
#
# THE CLASS
#
# Topology mode ships with no switch, so "off and on" is "without and with a
# topology graph registered".  Unless the gate itself runs the TCK and the
# differential with one registered, a change that breaks the paths a
# database with a topology graph takes passes it.
#
# THE RULE
#
#   - scripts/ci/tck-diff.sh runs a second pass with tck/run_tck.py --topology,
#     held to the same list (not only when the list is rewritten);
#   - tck/run_tck.py's --topology registers a topology graph
#     (pdb_mapped_graph_create_topology) when it sets up a runner database;
#   - scripts/ci/fastpath-diff.sh runs test/fastpath/topology_diff.py, and
#     stops when it fails;
#   - topology_diff.py registers its graph with pdb_mapped_graph_create_topology.

set -euo pipefail
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT" <<'PY'
import re
import sys

root = sys.argv[1]
errors = []

def read(path):
    try:
        return open(f"{root}/{path}", encoding="utf-8").read()
    except OSError:
        errors.append(f"{path}: not found")
        return ""

tck = read("scripts/ci/tck-diff.sh")
calls = re.findall(r'^\s*run_pass\s+(.*)$', tck, re.M)
if not any('"--topology"' in c for c in calls):
    errors.append("scripts/ci/tck-diff.sh: no TCK pass runs with --topology")
elif not re.search(r'run_pass[^\n]*"--topology"\s+0\s*\|\|\s*status=1', tck):
    errors.append("scripts/ci/tck-diff.sh: the --topology pass does not fail the run when it loses a scenario")

runner = read("tck/run_tck.py")
setup = re.search(r'def _setup_database\(self\).*?(?=\n    def |\n    # )', runner, re.S)
if not re.search(r'add_argument\(\s*"--topology"', runner):
    errors.append("tck/run_tck.py: no --topology option")
if not re.search(r'Executor\.topology\s*=\s*args\.topology', runner):
    errors.append("tck/run_tck.py: --topology does not reach the executors (Executor.topology)")
if not setup or "self.topology" not in setup.group(0) or "_TOPOLOGY_SQL" not in setup.group(0):
    errors.append("tck/run_tck.py: _setup_database does not register the topology graph")
if "pdb_mapped_graph_create_topology(" not in runner:
    errors.append("tck/run_tck.py: _TOPOLOGY_SQL registers no topology graph")

fp = read("scripts/ci/fastpath-diff.sh")
# It runs, and its failure ends the script with a failure: inline, or in
# the background beside the differential with its status waited on.
inline = r'^python3 test/fastpath/topology_diff\.py\b[^\n]*\|\|\s*exit 1'
beside = (r'^python3 test/fastpath/topology_diff\.py\b[^\n]*&\s*\n(\w+)=\$!\n.*?'
          r'^wait "\$\1"\n(\w+)=\$\?\n.*?^\[ \$\2 -eq 0 \] \|\| \{[^}\n]*exit 1; \}')
if not (re.search(inline, fp, re.M) or re.search(beside, fp, re.M | re.S)):
    errors.append("scripts/ci/fastpath-diff.sh: does not run test/fastpath/topology_diff.py, "
                  "stopping when it fails")
if "pdb_mapped_graph_create_topology" not in read("test/fastpath/topology_diff.py"):
    errors.append("test/fastpath/topology_diff.py: registers no topology graph")

if errors:
    print("check-topology-in-gate: FAIL")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print("check-topology-in-gate: OK (the TCK and the differential run with a topology graph)")
PY
