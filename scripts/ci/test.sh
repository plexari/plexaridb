#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run pg_regress tests via the standard test runner
set +e

echo "=== Regression Tests ==="

# Use the main schedule (the core and Cypher tests)
bash "$(dirname "${BASH_SOURCE[0]}")/../../test/run_regress.sh" main 2>&1
rc=$?

if [ $rc -eq 0 ]; then
    echo "PASS: Regression tests passed"
else
    echo "FAIL: Regression tests failed"
    exit 1
fi
