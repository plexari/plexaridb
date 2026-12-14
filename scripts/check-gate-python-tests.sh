#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-gate-python-tests.sh -- every tracked Python test file runs in the
# local gate.
#
# THE CLASS
#
# A pytest file outside the suites the local gate (./docker-dev.sh check)
# names runs only when someone remembers it, so its tests can fail, and
# the contracts they hold can drift, with no one told.
#
# THE RULE
#
# Every tracked test_*.py is named in docker-dev.sh's gate, except under
# drivers/python/tests (the gate runs it as a directory), paper/ (the
# paper's own deliverable, tested by paper/Makefile's eval-test and
# bench-test) and enterprise/.  The enterprise extension's tree is laid
# over this one from its own repository, so the gate cannot name its files;
# it runs every test_*.py git lists under enterprise/, and this check holds
# the gate to that line.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

missing=""
for f in $(git ls-files 'test_*.py' '*/test_*.py' | grep -Ev '^(drivers/python/tests|paper|enterprise)/'); do
    grep -qF "$f" docker-dev.sh || missing="$missing $f"
done
# The line that finds the enterprise tree's tests, and the one that runs
# what it found.
if ! grep -qF "git ls-files -- enterprise | grep -E '(^|/)test_[^/]*\.py\$')" docker-dev.sh ||
        ! grep -qF 'python3 -m pytest "${enterprise_tests[@]}"' docker-dev.sh; then
    echo "check-gate-python-tests: FAIL -- docker-dev.sh's Python step no longer finds and runs the test_*.py files under enterprise/"
    exit 1
fi
if [ -n "$missing" ]; then
    echo "check-gate-python-tests: FAIL -- not run by the gate (add them to docker-dev.sh's Python step):"
    for f in $missing; do echo "  $f"; done
    exit 1
fi
echo "check-gate-python-tests: PASS"
