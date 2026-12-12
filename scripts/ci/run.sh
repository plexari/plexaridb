#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run CI checks (build, lint, typecheck, tests, fuzz, crash safety)
set -e

DIR="$(cd "$(dirname "$0")" && pwd)"

echo "=== PlexariDB CI Checks ==="
for check in build lint typecheck test tap smoke; do
    echo ""
    echo "--- $check ---"
    bash "$DIR/${check}.sh" || { echo "FAIL: $check"; exit 1; }
done
echo ""
echo "=== All CI checks passed ==="
