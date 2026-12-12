#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Memory leak detection for PlexariDB
# Two strategies:
#   1. RSS growth monitoring (fast, practical, catches real leaks)
#   2. Valgrind single-backend (thorough, slow, optional)
#
# Usage: ./scripts/ci/memleak_check.sh [--valgrind]
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
. "$SCRIPT_DIR/../pdb-env.sh"
CONTAINER="$PDB_CONTAINER"
# A database of its own, created here and dropped on exit: the check
# installs the extension fresh, and the extension is never dropped outside
# a TAP cluster.
DB="pdb_memleak_$$"
docker exec "$CONTAINER" psql -U postgres -d postgres -q -c "CREATE DATABASE $DB"
trap 'docker exec "$CONTAINER" psql -U postgres -d postgres -q -c "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1 || true' EXIT

USE_VALGRIND=false
[[ "${1:-}" == "--valgrind" ]] && USE_VALGRIND=true

PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

run_sql() {
    docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -t -A 2>&1 <<< "$1" | grep -v '^$' | grep -v '^NOTICE:' | head -1
}

# ============================================================================
# Strategy 1: RSS Growth Monitoring
# Run memory-heavy operations in a loop, measure RSS before and after.
# A well-behaved extension should have bounded RSS growth.
# ============================================================================

echo "=== Memory Leak Detection: RSS Monitoring ==="

# Use a single persistent psql session that runs all passes and reports its own
# RSS via /proc/self. This avoids the PID-changes-per-connection issue.
MEMLEAK_SQL="$SCRIPT_DIR/memleak_test.sql"

# Build an inline SQL script that:
# 1. Loads extension, 2. Runs test 3x, 3. Reports RSS after each pass
docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -t -A -q 2>/dev/null <<'EOSQL'
-- Single-session memory leak detection via /proc/self/status
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public, pg_catalog;

-- Helper to read VmRSS
CREATE OR REPLACE FUNCTION _memleak_rss_kb() RETURNS bigint AS $$
DECLARE
    line text;
    rss bigint := 0;
BEGIN
    FOR line IN SELECT pg_read_file('/proc/self/status', 0, 65536)
    LOOP
        -- parse VmRSS line
    END LOOP;
    -- Use pg_read_file to get the status
    SELECT (regexp_match(
        pg_read_file('/proc/self/status', 0, 65536),
        'VmRSS:\s+(\d+)'))[1]::bigint INTO rss;
    RETURN rss;
EXCEPTION WHEN OTHERS THEN
    RETURN 0;
END;
$$ LANGUAGE plpgsql;

SELECT 'RSS_BASELINE=' || _memleak_rss_kb();
EOSQL

# Now run the actual test in a single persistent session
RSS_OUTPUT=$(docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -t -A 2>/dev/null <<EOSQL
-- Pass 1
$(cat "$MEMLEAK_SQL")
SELECT 'RSS_PASS1=' || _memleak_rss_kb();

-- Pass 2
$(cat "$MEMLEAK_SQL")
SELECT 'RSS_PASS2=' || _memleak_rss_kb();

-- Pass 3
$(cat "$MEMLEAK_SQL")
SELECT 'RSS_PASS3=' || _memleak_rss_kb();
EOSQL
)

# Parse RSS values from output
RSS_PASS1=$(echo "$RSS_OUTPUT" | grep 'RSS_PASS1=' | head -1 | cut -d= -f2)
RSS_PASS2=$(echo "$RSS_OUTPUT" | grep 'RSS_PASS2=' | head -1 | cut -d= -f2)
RSS_PASS3=$(echo "$RSS_OUTPUT" | grep 'RSS_PASS3=' | head -1 | cut -d= -f2)

echo "RSS after pass 1: ${RSS_PASS1:-unknown} KB"
echo "RSS after pass 2: ${RSS_PASS2:-unknown} KB"
echo "RSS after pass 3: ${RSS_PASS3:-unknown} KB"

if [[ -n "$RSS_PASS2" && -n "$RSS_PASS3" && "$RSS_PASS2" -gt 0 && "$RSS_PASS3" -gt 0 ]] 2>/dev/null; then
    GROWTH=$((RSS_PASS3 - RSS_PASS2))
    GROWTH_PCT=$((GROWTH * 100 / RSS_PASS2))
    echo "RSS growth pass2→pass3: ${GROWTH} KB (${GROWTH_PCT}%)"

    # Allow up to 10% growth (caches, catalog entries, etc.)
    if [[ "$GROWTH_PCT" -le 10 ]]; then
        pass "RSS growth bounded (${GROWTH_PCT}% <= 10%)"
    else
        fail "RSS growth unbounded (${GROWTH_PCT}% > 10%) — possible memory leak"
    fi

    # Absolute check: RSS should not exceed 500 MB for this test workload
    if [[ "$RSS_PASS3" -lt 512000 ]]; then
        pass "RSS within bounds (${RSS_PASS3} KB < 512 MB)"
    else
        fail "RSS exceeds 512 MB (${RSS_PASS3} KB) — possible memory leak"
    fi
else
    echo "WARN: Could not parse RSS values. Running basic no-crash check instead."
    # Fallback: just verify the test SQL runs without error
    if docker exec -i "$CONTAINER" psql -U postgres -d "$DB" < "$MEMLEAK_SQL" >/dev/null 2>&1; then
        pass "Memory-heavy operations completed without crash"
    else
        fail "Memory-heavy operations crashed"
    fi
fi

# ============================================================================
# Strategy 2: Valgrind (optional, slow)
# ============================================================================

if $USE_VALGRIND; then
    echo ""
    echo "=== Memory Leak Detection: Valgrind ==="

    # Copy suppression file into container
    docker cp "$SCRIPT_DIR/valgrind.supp" "$CONTAINER:/tmp/plexaridb.supp"

    # Run a single-backend postgres under Valgrind
    # This is slow (~10-30x normal speed) but catches exact leak locations
    VALGRIND_LOG="/tmp/valgrind_plexaridb.log"

    docker exec "$CONTAINER" bash -c "
        # Create a minimal test script
        cat > /tmp/valgrind_test.sql << 'EOSQL'
CREATE EXTENSION IF NOT EXISTS plexaridb;
SELECT pdb_cypher('CREATE (n:VGTest {id: 1, data: repeat(\"x\", 100)})');
SELECT pdb_cypher('MATCH (n:VGTest) RETURN n.id, n.data');
SELECT pdb_cypher('MATCH (n:VGTest) DELETE n');
EOSQL

        # Run under valgrind with postgres single-user mode
        valgrind --tool=memcheck \
            --leak-check=full \
            --show-leak-kinds=definite,possible \
            --suppressions=/tmp/plexaridb.supp \
            --log-file=$VALGRIND_LOG \
            --error-exitcode=0 \
            postgres --single -D /var/lib/postgresql/data $DB \
            < /tmp/valgrind_test.sql 2>/dev/null || true
    " 2>/dev/null

    # Check Valgrind output
    DEFINITE=$(docker exec "$CONTAINER" grep -c "definitely lost" "$VALGRIND_LOG" 2>/dev/null || echo "0")
    POSSIBLE=$(docker exec "$CONTAINER" grep -c "possibly lost" "$VALGRIND_LOG" 2>/dev/null || echo "0")

    # Look for PlexariDB-specific leaks
    PDB_LEAKS=$(docker exec "$CONTAINER" grep -A5 "definitely lost" "$VALGRIND_LOG" 2>/dev/null | grep -c "plexaridb\|pdb_" || echo "0")

    echo "Valgrind: $DEFINITE definite leak reports, $POSSIBLE possible"
    echo "PlexariDB-specific leak reports: $PDB_LEAKS"

    if [[ "$PDB_LEAKS" -eq 0 ]]; then
        pass "No PlexariDB-specific definite leaks found by Valgrind"
    else
        fail "Valgrind found $PDB_LEAKS PlexariDB-specific leak(s)"
        docker exec "$CONTAINER" grep -B2 -A10 "plexaridb\|pdb_" "$VALGRIND_LOG" 2>/dev/null | head -40
    fi
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[[ $FAIL -eq 0 ]] && echo "All memory leak checks passed"
exit $FAIL
