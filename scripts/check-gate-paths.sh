#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-gate-paths.sh -- the gate writes and reads its results only under
# its own run's directory, and keeps its own servers' logs.
#
# THE CLASS
#
# A gate in a lane container and a gate on the dev container run on one
# host.  A result file at a fixed path on the host (the verdicts, a step's
# output, a log a step writes) is overwritten by whichever gate writes it
# last, and the other gate's verdict then reads the wrong run.  Likewise a
# server the gate starts for its steps is removed when the gate ends, and
# its log with it: a failure seen in a step's diff cannot be attributed
# afterwards.
#
# THE RULE
#
# In docker-dev.sh and scripts/ci/gate-modes.sh, outside comment lines:
#   1. every /tmp path is one of the paths inside a container the gate
#      starts (/tmp/postgres.log, /tmp/initdb.log) or the run directories'
#      root, ${PDB_GATE_ROOT:-/tmp/pdb_gate}; a run's own directory is made
#      below the root, named by the container, the time, the mode and the
#      process id;
#   2. gate_servers_stop copies each server's /tmp/postgres.log into the
#      run's servers/ directory before it removes the container;
#   3. gate_server_start sets a log_line_prefix naming the process (%p)
#      and the database (%d).
# And in test/run_regress.sh, the failure archive keeps the server's log
# of the run (server.log), and the template is stamped with the library
# that built it (scripts/ci/library-id.sh, as the database's comment); the
# bench loader check (test/test_bench_harness.py) clones a template of its
# own, never contrib_regression_template, and compares that stamp with the
# installed library before it clones.
#
# KNOWN LIMITS: a path spelled through a variable that holds a literal
# /tmp path set elsewhere is not followed.
#
# Exit 0 when clean, 1 with the findings otherwise.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import re, sys

ALLOWED = {"/tmp/postgres.log", "/tmp/initdb.log"}
ROOT_DEFAULT = "${PDB_GATE_ROOT:-/tmp/pdb_gate}"
TMP = re.compile(r"/tmp/[A-Za-z0-9_.<>/-]*")
bad = []


def body(text, name):
    """The text of the shell function NAME, up to its closing brace."""
    m = re.search(r"(?m)^%s\(\) \{\n(.*?)^\}" % re.escape(name), text, re.S)
    return m.group(1) if m else None


for path in ("docker-dev.sh", "scripts/ci/gate-modes.sh"):
    with open(path, encoding="utf-8") as fh:
        for no, line in enumerate(fh, 1):
            if line.lstrip().startswith("#"):
                continue
            rest = line.replace(ROOT_DEFAULT, "")
            for hit in TMP.findall(rest):
                if hit not in ALLOWED:
                    bad.append(f"{path}:{no}: fixed host path {hit}; write under "
                               f"the run's directory ({ROOT_DEFAULT}/<container>/<run>)")

dev = open("docker-dev.sh", encoding="utf-8").read()
stop = body(dev, "gate_servers_stop")
if stop is None:
    bad.append("docker-dev.sh: no gate_servers_stop")
else:
    copy = stop.find("/tmp/postgres.log")
    rm = stop.find("docker rm")
    if copy < 0 or "GATE_SERVER_LOG_DIR" not in stop or (rm >= 0 and copy > rm):
        bad.append("docker-dev.sh: gate_servers_stop removes a server without first copying "
                   "its /tmp/postgres.log into $GATE_SERVER_LOG_DIR")
start = body(dev, "gate_server_start")
if start is None:
    bad.append("docker-dev.sh: no gate_server_start")
else:
    m = re.search(r"log_line_prefix\s*=\s*'([^']*)'", start)
    if not m or "%p" not in m.group(1) or "%d" not in m.group(1):
        bad.append("docker-dev.sh: gate_server_start sets no log_line_prefix naming the "
                   "process (%p) and the database (%d)")

regress = open("test/run_regress.sh", encoding="utf-8").read()
if not re.search(r"\$archive/server\.log", regress):
    bad.append("test/run_regress.sh: the failure archive keeps no server.log of the run")
if not re.search(r"COMMENT ON DATABASE \$TEMPLATE IS 'plexaridb library \$lib_id'", regress):
    bad.append("test/run_regress.sh: the template is not stamped with the library that built it")
bench = open("test/test_bench_harness.py", encoding="utf-8").read()
if re.search(r"TEMPLATE contrib_regression_template", bench):
    bad.append("test/test_bench_harness.py: a database cloned from contrib_regression_template, "
               "which whatever regress run last built")
if 'stamp != f"plexaridb library {installed}"' not in bench:
    bad.append("test/test_bench_harness.py: the loader check's template stamp is not compared "
               "with the installed library")

if bad:
    print("check-gate-paths: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-gate-paths: OK -- the gate's results live under its run's directory; "
      "its servers' logs are kept")
PY
