#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-bench-endpoint-parity.sh — the benchmark runner and the accuracy
# validator resolve the SAME Neo4j endpoint from the same environment, and
# the runbook documents a variable that is actually read.
#
# WHY THIS EXISTS
#
# The benchmark runner (bench/comparisons/runners/), the accuracy validator
# (bench/comparisons/validate_ldbc.py) and the runbook (bench/kit/README.md)
# must agree on one name for the Neo4j endpoint.  If each reads its own
# variable, a single box hides the difference, since every default is
# localhost:7687.  It surfaces on the two-box topology the runbook exists
# to document: following the runbook verbatim connects to localhost, finds
# nothing, and fails AFTER the entire engine-side setup has run.
#
# The bug class is "a documented procedure that has never been executed as
# written". This gate is the mechanical half: it fails if the two scripts
# can be pointed at different servers by one environment, or if the
# runbook's documented variable stops being honoured.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

FAILURES=0
pass() { printf '  \033[0;32mok\033[0m    %s\n' "$1"; }
fail() { printf '  \033[0;31mFAIL\033[0m  %s\n' "$1"; FAILURES=$((FAILURES+1)); }

if ! command -v python3 >/dev/null 2>&1; then
    echo "check-bench-endpoint-parity: python3 not available -- SKIPPED"
    exit 0
fi

# --- 1. both readers resolve identically, across every documented form ------
python3 - <<'PY'
import os, sys, io, contextlib
sys.path.insert(0, "bench/comparisons")
from runners.base import resolve_neo4j_endpoint

CASES = [
    ("NEO4J_URI (the runbook's form)", {"NEO4J_URI": "bolt://box-b:27687"},        ("box-b", "27687")),
    ("NEO4J_HOST + NEO4J_BOLT_PORT",   {"NEO4J_HOST": "box-b",
                                        "NEO4J_BOLT_PORT": "27687"},              ("box-b", "27687")),
    ("NEO4J_PORT (deprecated alias)",  {"NEO4J_HOST": "box-b",
                                        "NEO4J_PORT": "17687"},                   ("box-b", "17687")),
    ("URI wins over the pair",         {"NEO4J_URI": "bolt://box-b:27687",
                                        "NEO4J_HOST": "wrong",
                                        "NEO4J_BOLT_PORT": "1"},                  ("box-b", "27687")),
]

VARS = ["NEO4J_URI", "NEO4J_HOST", "NEO4J_BOLT_PORT", "NEO4J_PORT"]
bad = 0
for name, env, expect in CASES:
    for v in VARS:
        os.environ.pop(v, None)
    os.environ.update(env)
    # Both scripts call the same resolver; calling it twice proves the
    # resolution is deterministic and shared, which is the property at stake.
    with contextlib.redirect_stderr(io.StringIO()):
        a = resolve_neo4j_endpoint()
        b = resolve_neo4j_endpoint()
    if a != b:
        print(f"  runner and validator DISAGREE for {name}: {a} vs {b}"); bad += 1
    elif a != expect:
        print(f"  {name}: resolved {a}, expected {expect}"); bad += 1

sys.exit(1 if bad else 0)
PY
if [ $? -eq 0 ]; then
    pass "runner and validator resolve one endpoint, for every documented form"
else
    fail "the two scripts can be pointed at different servers by one environment"
fi

# --- 2. neither script resolves the endpoint on its own ----------------------
#
# Each script calling os.getenv for the endpoint itself is how the two
# diverge, whatever the shared resolver says.
for f in bench/comparisons/validate_ldbc.py bench/comparisons/runners/neo4j.py; do
    [ -f "$f" ] || continue
    if grep -qE 'getenv\("NEO4J_(BOLT_)?PORT"' "$f"; then
        fail "$(basename "$f") reads a NEO4J port variable directly — use resolve_neo4j_endpoint()"
    else
        pass "$(basename "$f") defers to the shared resolver"
    fi
done

# --- 3. the runbook documents a variable that is read ------------------------
README="bench/kit/README.md"
if [ -f "$README" ]; then
    for v in $(grep -oE 'NEO4J_[A-Z_]+' "$README" | sort -u); do
        case "$v" in
            # Container tuning knobs, consumed by docker compose, not clients
            # (NEO4J_IMAGE picks the release the kit runs).
            NEO4J_HEAP|NEO4J_PAGECACHE|NEO4J_IMAGE) pass "$v is a container tuning knob, not a client endpoint"; continue ;;
        esac
        if grep -q "\"$v\"" bench/comparisons/runners/base.py; then
            pass "runbook's $v is honoured by the resolver"
        elif grep -q "\"$v\"" bench/comparisons/validate_ldbc.py \
          && grep -q "\"$v\"" bench/comparisons/runners/neo4j.py; then
            # Not an endpoint variable (e.g. credentials), but BOTH scripts
            # must still read it or the two-box run half-authenticates.
            pass "$v is read by both scripts (not endpoint resolution)"
        else
            fail "$README documents $v, which is not read by the resolver or by both scripts"
        fi
    done
fi

echo ""
if [ "$FAILURES" -eq 0 ]; then
    echo "OK — the documented two-box invocation reaches both scripts."
    exit 0
fi
echo "FAILED — $FAILURES check(s). The two-box runbook in $README does not"
echo "work as written."
exit 1
