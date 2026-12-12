#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Sanitizer smoke test, run inside the sanitizer container (built with
# AddressSanitizer and UndefinedBehaviorSanitizer).
#
# 1. initdb a fresh data directory, or reuse an existing one
# 2. start postmaster with libasan + libubsan LD_PRELOAD'd
# 3. CREATE EXTENSION plexaridb (sanitizer-instrumented)
# 4. Run basic CREATE/MATCH/DELETE Cypher to provoke any use after free,
#    out-of-bounds access or undefined behavior
# 5. Stop postmaster, dump /tmp/asan.* and /tmp/ubsan.* reports
# 6. Exit nonzero if any sanitizer report was produced or a query failed
# ============================================================================
set -eu
set -o pipefail

PG_VERSION="${PG_VERSION:-16}"
PG_BIN="/usr/lib/postgresql/${PG_VERSION}/bin"
PGDATA="${PGDATA:-/var/lib/postgresql/data}"
# Which sanitizers were compiled in (set by the Dockerfile at build time),
# so a runtime that wasn't built in isn't preloaded.
SAN="${PLEXARIDB_SANITIZER:-address,undefined}"

PRELOAD=""
case "$SAN" in
    *address*)
        LIB=$(gcc -print-file-name=libasan.so)
        PRELOAD="$PRELOAD $LIB"
        ;;
esac
case "$SAN" in
    *undefined*)
        LIB=$(gcc -print-file-name=libubsan.so)
        PRELOAD="$PRELOAD $LIB"
        ;;
esac
PRELOAD="${PRELOAD# }"

echo "[smoke] PG_VERSION=$PG_VERSION  PGDATA=$PGDATA"
echo "[smoke] SANITIZER=$SAN  LD_PRELOAD=$PRELOAD"

# initdb only if the data directory is empty, so the container can be
# run again on the same volume.
if [ ! -s "$PGDATA/PG_VERSION" ]; then
    echo "[smoke] initdb -> $PGDATA"
    "$PG_BIN/initdb" -D "$PGDATA"
    echo "shared_preload_libraries = 'plexaridb'" >> "$PGDATA/postgresql.conf"
fi

echo "[smoke] starting postmaster with LD_PRELOAD=\"$PRELOAD\""
LD_PRELOAD="$PRELOAD" \
    "$PG_BIN/pg_ctl" start -D "$PGDATA" -l /tmp/pglog
echo "[smoke] pg_ctl start returned"

# Wait up to 30 seconds for the server to accept connections
READY=0
for i in $(seq 1 60); do
    if "$PG_BIN/pg_isready" -q; then
        READY=1
        echo "[smoke] postmaster ready (${i}/60)"
        break
    fi
    sleep 0.5
done
if [ "$READY" -eq 0 ]; then
    echo "[smoke] FAIL: postmaster did not become ready in 30s"
    echo "=== pglog ==="
    cat /tmp/pglog 2>/dev/null || echo "(no log)"
    exit 1
fi

# Create the database and the extension if they don't exist yet
if ! "$PG_BIN/psql" -lqt | cut -d \| -f 1 | grep -cw sanitizer_test >/dev/null; then
    echo "[smoke] createdb sanitizer_test"
    "$PG_BIN/createdb" sanitizer_test
fi
echo "[smoke] CREATE EXTENSION plexaridb"
"$PG_BIN/psql" -d sanitizer_test -c "CREATE EXTENSION IF NOT EXISTS plexaridb;"

echo "[smoke] running Cypher smoke queries (exercising UB-prone paths)"
# Stress UB-prone surfaces: integer/float arithmetic, casts, string indexing,
# variable-length path expansion (allocation math), aggregations (overflow
# risk), ORDER BY (comparator alignment), DETACH DELETE on a connected
# graph (pointer math on edges), JSON-property mutation, IN-list filtering.
# The query output goes to /tmp/smoke-sql.out, not the log, so noisy
# results don't drown the diagnostic lines; its tail is printed when a
# query fails.  set -e would end the script at a failing psql, before that
# tail and the sanitizer reports: its status is taken instead and decides
# the verdict at the end.
set +e
timeout 120 "$PG_BIN/psql" -v ON_ERROR_STOP=1 -d sanitizer_test >/tmp/smoke-sql.out 2>&1 <<'SQL'
SET search_path = plexaridb, public;

-- 1. CREATE: nodes with mixed property types (string/int/float/bool/array)
SELECT pdb_cypher('CREATE (:S {name: "Alice",  age: 30, height: 1.65, active: true,  tags: ["a", "b", "c"]})');
SELECT pdb_cypher('CREATE (:S {name: "Bob",    age: 25, height: 1.80, active: false, tags: ["x"]})');
SELECT pdb_cypher('CREATE (:S {name: "Carol",  age: 40, height: 1.72, active: true,  tags: []})');
SELECT pdb_cypher('CREATE (:S {name: "Dave",   age: 28, height: 1.91, active: true,  tags: ["solo"]})');
SELECT pdb_cypher('CREATE (:S {name: "Eve",    age: 33, height: 1.58, active: false, tags: ["e","f","g","h"]})');

-- 2. CREATE: edges forming a connected graph with edge properties
SELECT pdb_cypher('MATCH (a:S {name: "Alice"}), (b:S {name: "Bob"})   CREATE (a)-[:K {since: 2020, weight: 0.5}]->(b)');
SELECT pdb_cypher('MATCH (a:S {name: "Bob"}),   (b:S {name: "Carol"}) CREATE (a)-[:K {since: 2021, weight: 0.9}]->(b)');
SELECT pdb_cypher('MATCH (a:S {name: "Carol"}), (b:S {name: "Dave"})  CREATE (a)-[:K {since: 2022, weight: 0.3}]->(b)');
SELECT pdb_cypher('MATCH (a:S {name: "Dave"}),  (b:S {name: "Eve"})   CREATE (a)-[:K {since: 2023, weight: 0.7}]->(b)');
SELECT pdb_cypher('MATCH (a:S {name: "Alice"}), (b:S {name: "Eve"})   CREATE (a)-[:K {since: 2019, weight: 0.1}]->(b)');

-- 3. Variable-length path expansion (allocation/copy math) at multiple bounds
SELECT pdb_cypher('MATCH (n:S)-[*1..1]->(m) RETURN count(m)');
SELECT pdb_cypher('MATCH (n:S)-[*1..3]->(m) RETURN count(m)');
SELECT pdb_cypher('MATCH (n:S)-[*2..4]->(m) RETURN count(m)');

-- 4. Aggregations — overflow-prone math, comparator paths
SELECT pdb_cypher('MATCH (n:S) RETURN sum(n.age) AS total_age, avg(n.height) AS avg_h, min(n.age) AS min_a, max(n.age) AS max_a');
SELECT pdb_cypher('MATCH (n:S) RETURN count(n) AS c, count(DISTINCT n.active) AS distinct_active');

-- 5. ORDER BY + LIMIT — sort-comparator and slice paths
SELECT pdb_cypher('MATCH (n:S) RETURN n.name AS nm, n.age AS a ORDER BY n.age DESC LIMIT 3');
SELECT pdb_cypher('MATCH (n:S) RETURN n.name AS nm, n.age AS a ORDER BY n.age ASC, n.name DESC LIMIT 100');

-- 6. WHERE with arithmetic and IN-list (boundary comparisons)
SELECT pdb_cypher('MATCH (n:S) WHERE n.age > 25 AND n.age < 40 AND n.active = true RETURN n.name');
SELECT pdb_cypher('MATCH (n:S) WHERE n.name IN ["Alice","Carol","Eve"] RETURN n.name');

-- 7. String functions — indexing and offset math
SELECT pdb_cypher('MATCH (n:S) RETURN substring(n.name, 0, 3) AS s');
SELECT pdb_cypher('MATCH (n:S) RETURN toUpper(n.name) AS u, toLower(n.name) AS l, size(n.name) AS sz');

-- 8. Math functions — boundary inputs
SELECT pdb_cypher('MATCH (n:S) RETURN abs(n.age) AS a, sqrt(n.height) AS sq, round(n.height, 1) AS r');

-- 9. SET property + RETURN — JSONB mutation path
SELECT pdb_cypher('MATCH (n:S {name: "Alice"}) SET n.score = 99, n.tags = ["x","y","z"] RETURN n.score, n.tags');

-- 10. DETACH DELETE on a connected graph — exercises edge-pointer cleanup
SELECT pdb_cypher('MATCH (n:S) DETACH DELETE n RETURN count(n)');
SQL
SMOKE_RC=$?
set -e
echo "[smoke] cypher smoke rc=$SMOKE_RC"
if [ "$SMOKE_RC" -ne 0 ]; then
    echo "[smoke] === SQL output (last 40 lines) ==="
    tail -40 /tmp/smoke-sql.out 2>/dev/null || true
fi

# Optional: run a pg_regress schedule under the sanitizer, named by the
# REGRESS_MODE environment variable (e.g. REGRESS_MODE=main).  Off by
# default, so the basic smoke test stays fast and self-contained.
if [ -n "${REGRESS_MODE:-}" ]; then
    echo ""
    echo "[smoke] running pg_regress schedule '$REGRESS_MODE' under sanitizer"
    PG_REGRESS="/usr/lib/postgresql/${PG_VERSION}/lib/pgxs/src/test/regress/pg_regress"
    REGRESS_DB="contrib_regression"
    SCHEDULE_FILE="/plexaridb/test/schedule/${REGRESS_MODE}.schedule"
    if [ ! -f "$SCHEDULE_FILE" ]; then
        echo "[smoke] FAIL: schedule file not found: $SCHEDULE_FILE"
        exit 1
    fi
    # A fresh database with the extension (pg_regress --use-existing needs both)
    "$PG_BIN/dropdb" --if-exists "$REGRESS_DB" 2>/dev/null || true
    "$PG_BIN/createdb" "$REGRESS_DB"
    "$PG_BIN/psql" -d "$REGRESS_DB" -c "CREATE EXTENSION plexaridb;"
    "$PG_BIN/psql" -d "$REGRESS_DB" -c "CREATE EXTENSION IF NOT EXISTS pgcrypto;" >/dev/null
    "$PG_BIN/psql" -d "$REGRESS_DB" -c "CREATE EXTENSION IF NOT EXISTS pg_trgm;" >/dev/null
    "$PG_BIN/psql" -d "$REGRESS_DB" -c "ALTER DATABASE \"$REGRESS_DB\" SET search_path = plexaridb, public, pg_catalog;" >/dev/null
    # The optional modules and the audit log, as test/run_regress.sh sets
    # them up: the optional modules are not part of the extension, and the
    # audit log is created on first use, while the tests read it from their
    # first statement.
    PATH="$PG_BIN:$PATH" PDB_OPTIONAL_MODULES=all \
        /plexaridb/scripts/load_runtime_modules.sh local "$REGRESS_DB" /plexaridb/sql/modules
    "$PG_BIN/psql" -d "$REGRESS_DB" -c "SELECT plexaridb.pdb_audit_log_create();" >/dev/null
    # Use /tmp as the output directory: /plexaridb/test/ is owned by root
    # (the image's COPY ran as root), and pg_regress writes
    # regression.out, regression.diffs and results/ there otherwise.
    REGRESS_OUT=/tmp/pg_regress_out
    mkdir -p "$REGRESS_OUT/results"
    set +e
    "$PG_REGRESS" \
        --dbname="$REGRESS_DB" \
        --inputdir=/plexaridb/test \
        --outputdir="$REGRESS_OUT" \
        --bindir="$PG_BIN" \
        --use-existing \
        --schedule="$SCHEDULE_FILE" 2>&1 | tee /tmp/regress.out
    REGRESS_RC=${PIPESTATUS[0]}
    set -e
    # Print the diffs, if any, to show what failed
    if [ -s "$REGRESS_OUT/regression.diffs" ]; then
        echo "[smoke] === regression.diffs (first 200 lines) ==="
        head -200 "$REGRESS_OUT/regression.diffs"
    fi
    echo "[smoke] pg_regress rc=$REGRESS_RC"
fi

echo "[smoke] stopping postmaster"
"$PG_BIN/pg_ctl" stop -D "$PGDATA" -w 2>/dev/null || true

echo ""
echo "=== ASan reports ==="
SAN_FILES=$(ls /tmp/asan.* 2>/dev/null || true)
if [ -n "$SAN_FILES" ]; then
    cat $SAN_FILES
    SAN_FOUND=1
else
    echo "(none)"
    SAN_FOUND=0
fi

echo ""
echo "=== UBSan reports ==="
UBSAN_FILES=$(ls /tmp/ubsan.* 2>/dev/null || true)
if [ -n "$UBSAN_FILES" ]; then
    cat $UBSAN_FILES
    UBSAN_FOUND=1
else
    echo "(none)"
    UBSAN_FOUND=0
fi

echo ""
echo "=== Postmaster log: sanitizer-relevant lines ==="
grep -iE 'sanitizer|asan|ubsan|runtime error|stack overflow' /tmp/pglog 2>/dev/null || echo "(none)"

REGRESS_RC=${REGRESS_RC:-0}
if [ "$SAN_FOUND" -ne 0 ] || [ "$UBSAN_FOUND" -ne 0 ] || [ "$SMOKE_RC" -ne 0 ] || [ "$REGRESS_RC" -ne 0 ]; then
    echo ""
    echo "[smoke] FAIL: sanitizer detected issues, smoke query failed, or regress failed"
    echo "       SMOKE_RC=$SMOKE_RC REGRESS_RC=$REGRESS_RC ASAN=$SAN_FOUND UBSAN=$UBSAN_FOUND"
    exit 1
fi

echo ""
echo "[smoke] PASS: no sanitizer issues detected"
