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
# 5. With REGRESS_MODE naming a pg_regress schedule, run it, each test in
#    a database of its own
# 6. Stop postmaster, print the sanitizer reports: the files /tmp/asan.*
#    and /tmp/ubsan.*, and the lines the runtimes wrote to the server log
# 7. Exit nonzero if any sanitizer report was produced, a query failed or
#    a test of the schedule failed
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
    # The settings of the dev container (docker-compose.yml), which the
    # tests' expected output was recorded under: the janitor off (the
    # tests drive their own store rebuilds), prepared transactions (the
    # main schedule prepares one), the dev container's buffer of pending
    # writes, and its memory and planner settings.
    cat >> "$PGDATA/postgresql.conf" <<'CONF'
shared_preload_libraries = 'plexaridb'
plexaridb.csr_janitor_enabled = off
plexaridb.delta_capacity = 250000
max_prepared_transactions = 8
shared_buffers = 1GB
work_mem = 64MB
maintenance_work_mem = 1GB
effective_cache_size = 4GB
random_page_cost = 1.1
max_parallel_workers_per_gather = 4
max_parallel_workers = 8
CONF
fi

# The stack depth limit.  An instrumented frame is several times the size
# of a plain one, so at the server's default limit a query the tests nest
# deeply stops with "stack depth limit exceeded" where the plain build
# answers it.  The limit is raised to match where the process stack can
# hold it: scripts/ci/sanitizer.sh asks docker for a 64 MB stack.  Under
# a smaller stack the server would refuse the setting and not start, so
# there the default stands, which is enough for the smoke queries.
STACK_OPT=""
STACK_KB=$(ulimit -s)
if [ "$STACK_KB" = "unlimited" ] || [ "$STACK_KB" -ge 32768 ]; then
    STACK_OPT="-c max_stack_depth=12MB"
else
    echo "[smoke] process stack is ${STACK_KB} kB: the server keeps its default stack depth limit"
fi

echo "[smoke] starting postmaster with LD_PRELOAD=\"$PRELOAD\""
LD_PRELOAD="$PRELOAD" \
    "$PG_BIN/pg_ctl" start -D "$PGDATA" -l /tmp/pglog ${STACK_OPT:+-o "$STACK_OPT"}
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
    REGRESS_TEMPLATE="contrib_regression_template"
    SCHEDULE_FILE="/plexaridb/test/schedule/${REGRESS_MODE}.schedule"
    if [ ! -f "$SCHEDULE_FILE" ]; then
        echo "[smoke] FAIL: schedule file not found: $SCHEDULE_FILE"
        exit 1
    fi
    # Each test runs in a database of its own, cloned from this template,
    # as test/run_regress.sh and scripts/ci/build-matrix.sh run it: the
    # tests assume an empty graph and leave theirs behind.  The template
    # is created from template0 with the locale the expected output was
    # recorded under, and holds the extension, the two extensions the
    # tests use from its schema, the optional modules (they are not part
    # of the extension) and the audit log (created on first use, while
    # the tests read it from their first statement).
    "$PG_BIN/psql" -X -q -d postgres -c "DROP DATABASE IF EXISTS $REGRESS_TEMPLATE" >/dev/null
    "$PG_BIN/createdb" --template=template0 --locale=C.UTF-8 "$REGRESS_TEMPLATE"
    "$PG_BIN/psql" -X -q -d postgres -c "ALTER DATABASE $REGRESS_TEMPLATE SET search_path = plexaridb, public, pg_catalog" >/dev/null
    "$PG_BIN/psql" -X -q -d "$REGRESS_TEMPLATE" -c "CREATE EXTENSION plexaridb;"
    "$PG_BIN/psql" -X -q -d "$REGRESS_TEMPLATE" -c "CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA plexaridb;" >/dev/null
    "$PG_BIN/psql" -X -q -d "$REGRESS_TEMPLATE" -c "CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA plexaridb;" >/dev/null
    PATH="$PG_BIN:$PATH" PDB_OPTIONAL_MODULES=all \
        /plexaridb/scripts/load_runtime_modules.sh local "$REGRESS_TEMPLATE" /plexaridb/sql/modules
    "$PG_BIN/psql" -X -q -d "$REGRESS_TEMPLATE" -c "SELECT plexaridb.pdb_audit_log_create();" >/dev/null
    # Use /tmp as the output directory: /plexaridb/test/ is owned by root
    # (the image's COPY ran as root), and pg_regress writes
    # regression.out, regression.diffs and results/ there otherwise.
    REGRESS_OUT=/tmp/pg_regress_out
    mkdir -p "$REGRESS_OUT/results"
    : > /tmp/regression.diffs
    REGRESS_TOTAL=0
    REGRESS_FAILED=0
    set +e
    for t in $(grep '^test:' "$SCHEDULE_FILE" | cut -d: -f2); do
        REGRESS_TOTAL=$((REGRESS_TOTAL + 1))
        # A server that died under the test before (the address sanitizer
        # stops the backend at a report, and the server then restarts) is
        # waited for, so the tests after it still run.
        for i in $(seq 1 60); do "$PG_BIN/pg_isready" -q && break; sleep 1; done
        "$PG_BIN/psql" -X -q -d postgres -c "DROP DATABASE IF EXISTS $REGRESS_DB WITH (FORCE)" >/dev/null 2>&1
        "$PG_BIN/psql" -X -q -d postgres -c "CREATE DATABASE $REGRESS_DB TEMPLATE $REGRESS_TEMPLATE" >/dev/null
        # A clone does not copy the template's search_path setting.
        "$PG_BIN/psql" -X -q -d postgres -c "ALTER DATABASE $REGRESS_DB SET search_path = plexaridb, public, pg_catalog" >/dev/null
        rm -f "$REGRESS_OUT/regression.diffs"
        if "$PG_REGRESS" \
                --dbname="$REGRESS_DB" \
                --inputdir=/plexaridb/test \
                --outputdir="$REGRESS_OUT" \
                --bindir="$PG_BIN" \
                --use-existing \
                "$t" > /tmp/regress-one.out 2>&1; then
            echo "ok - $t"
        else
            REGRESS_FAILED=$((REGRESS_FAILED + 1))
            echo "not ok - $t"
            cat "$REGRESS_OUT/regression.diffs" >> /tmp/regression.diffs 2>/dev/null
        fi
    done
    set -e
    if [ "$REGRESS_FAILED" -eq 0 ]; then
        echo "[smoke] All $REGRESS_TOTAL tests passed"
        REGRESS_RC=0
    else
        echo "[smoke] $REGRESS_FAILED of $REGRESS_TOTAL tests failed"
        echo "[smoke] === regression.diffs (first 200 lines) ==="
        head -200 /tmp/regression.diffs
        REGRESS_RC=1
    fi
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

# A runtime that cannot write its report file, or was not told to, writes
# the report to the server's standard error, which is the server log; a
# report there counts as one in a file does.  Each distinct line is
# printed once, with the number of times it was written: a schedule
# reaches the same line of code many times over.
echo ""
echo "=== Server log: sanitizer reports (count, line) ==="
LOG_FOUND=0
if grep -E 'runtime error:|AddressSanitizer|LeakSanitizer|UndefinedBehaviorSanitizer' /tmp/pglog \
        2>/dev/null | sed -E 's/0x[0-9a-f]+/0x.../g' | sort | uniq -c | sort -rn > /tmp/pglog-sanitizer; then
    :
fi
if [ -s /tmp/pglog-sanitizer ]; then
    cat /tmp/pglog-sanitizer
    LOG_FOUND=1
else
    echo "(none)"
fi

REGRESS_RC=${REGRESS_RC:-0}
if [ "$SAN_FOUND" -ne 0 ] || [ "$UBSAN_FOUND" -ne 0 ] || [ "$LOG_FOUND" -ne 0 ] || [ "$SMOKE_RC" -ne 0 ] || [ "$REGRESS_RC" -ne 0 ]; then
    echo ""
    echo "[smoke] FAIL: sanitizer detected issues, smoke query failed, or regress failed"
    echo "       SMOKE_RC=$SMOKE_RC REGRESS_RC=$REGRESS_RC ASAN=$SAN_FOUND UBSAN=$UBSAN_FOUND SERVER_LOG=$LOG_FOUND"
    exit 1
fi

echo ""
echo "[smoke] PASS: no sanitizer issues detected"
