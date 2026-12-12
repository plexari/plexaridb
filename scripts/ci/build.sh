#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Build check - COLD build from a clean tree.
#
# This is the leg that catches build breaks which only surface from
# scratch: generated SQL (plexaridb--0.1.0.sql) not wired into `all`, the
# enterprise extension failing to link, the Bolt server failing to build,
# etc.
#
# Why `make clean` matters: smoke.sh deliberately takes a fast path and
# SKIPS the rebuild whenever a plexaridb.so already exists (which it always
# does in the live dev container). That means incremental CI never compiles
# from scratch, so a Makefile that no longer builds cold passes every other
# leg. This leg forces the cold path: clean, then build + install both
# extensions exactly as the Docker image build does.
set +e
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "=== Build Check (cold) ==="

# Cold build of the core extension from a clean object tree.
echo "--- make clean && make (core) ---"
run_in_pg "make clean >/dev/null 2>&1; make -j4 2>&1 | tail -5"
if ! run_in_pg "test -f plexaridb.so"; then
    echo "FAIL: cold 'make' did not produce plexaridb.so"
    exit 1
fi
echo "PASS: core extension built cold"

echo "--- make install (core) ---"
if ! run_in_pg "make install 2>&1 | tail -3"; then
    echo "FAIL: 'make install' failed (often a missing generated DATA file, e.g. plexaridb--0.1.0.sql)"
    exit 1
fi
echo "PASS: core extension installed"

# The enterprise extension (BSL) links against the core .so via the ABI
# surface; a cold build is the only place an ABI symbol mismatch or a
# non-PIC object in it shows up.
# The public tree carries the core only (no enterprise/).
if [ -d enterprise ]; then
    echo "--- make enterprise && make enterprise-install ---"
    if ! run_in_pg "make enterprise 2>&1 | tail -3 && make enterprise-install 2>&1 | tail -2"; then
        echo "FAIL: plexaridb_enterprise failed to build/install"
        exit 1
    fi
    echo "PASS: plexaridb_enterprise built + installed"
else
    echo "--- no enterprise/ here (the core-only tree): enterprise build skipped ---"
fi

# Build the standalone Bolt server (the Rust workspace in bolt/, built by
# cargo).
echo "--- make plexaridb-bolt ---"
run_in_pg "make plexaridb-bolt 2>&1 | tail -3"
if ! run_in_pg "test -f plexaridb-bolt"; then
    echo "FAIL: plexaridb-bolt daemon failed to build"
    exit 1
fi
echo "PASS: plexaridb-bolt built"

# Sanity: the freshly-built .so actually loads and registers functions.
FUNC_COUNT=$(run_psql "SELECT count(*) FROM pg_proc WHERE proname LIKE 'pdb_%';" "plexaridb" 2>&1 | grep -oE '[0-9]+' | head -1)
if [ -n "$FUNC_COUNT" ] && [ "$FUNC_COUNT" -gt 100 ]; then
    echo "PASS: extension loads ($FUNC_COUNT pdb_* functions)"
else
    echo "FAIL: extension did not load properly ($FUNC_COUNT functions)"
    exit 1
fi

echo "PASS: cold build check passed"
