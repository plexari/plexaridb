#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Differential Neo4j-parity check: run the same statements against
# PlexariDB (Bolt) and a real Neo4j+APOC and diff results.
# Skips cleanly when either engine or the neo4j driver is unavailable.
set +e

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

if ! python3 -c "import neo4j" 2>/dev/null; then
    echo "SKIP: python neo4j driver not installed"
    exit 0
fi

python3 "$REPO_ROOT/test/differential/run_differential.py" "$@"
rc=$?
if [ $rc -eq 2 ]; then
    echo "SKIP: engine(s) unreachable (PlexariDB Bolt or Neo4j container down)"
    exit 0
fi
exit $rc
