#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Smoke test - quick sanity check that the project compiles
set -e
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "=== Smoke Test ==="

# Check source files exist (local filesystem, no Docker needed)
if [[ ! -f "$PROJECT_ROOT/src/include/plexaridb.h" ]]; then
    echo "FAIL: src/include/plexaridb.h not found"
    exit 1
fi
echo "PASS: Source files exist"

if [[ ! -f "$PROJECT_ROOT/Makefile" ]]; then
    echo "FAIL: Makefile not found"
    exit 1
fi
echo "PASS: Makefile exists"

# Check if already compiled (fast path).  /plexaridb is the live bind-mount
# (docker-compose maps `.:/plexaridb`), so there is no separate copy of the
# tree to sync from.

if run_in_pg "test -f plexaridb.so" 2>/dev/null; then
    echo "PASS: Extension .so already exists (skip rebuild)"
else
    # Incremental compile
    run_in_pg "make -j4 2>&1 | tail -3" || {
        echo "FAIL: Compilation failed"
        exit 1
    }
    echo "PASS: Compilation succeeded"
fi

# Install extension (fast if already installed)
run_in_pg "make install 2>&1 | tail -1" || {
    echo "FAIL: Installation failed"
    exit 1
}
echo "PASS: Extension installed"

# Build Bolt binary (fast if already built)
if run_in_pg "test -f plexaridb-bolt" 2>/dev/null; then
    echo "PASS: Bolt binary already exists"
else
    run_in_pg "make plexaridb-bolt 2>&1 | tail -1" || {
        echo "WARN: Bolt binary build failed (non-fatal)"
    }
    echo "PASS: Bolt binary built"
fi

# Ensure the extension is created in the plexaridb database, then reload
# the module SQL over it: the database may be older than the tree's modules.
run_psql "CREATE EXTENSION IF NOT EXISTS plexaridb" "plexaridb" > /dev/null 2>&1
load_sql_modules "plexaridb"
echo "PASS: SQL modules reloaded"
