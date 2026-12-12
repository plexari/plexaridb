#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run pg_regress tests with module preloading
#
# Usage:
#   ./test/run_regress.sh              # Run main schedule
#   ./test/run_regress.sh main         # Run main schedule
#   ./test/run_regress.sh all          # Every schedule
#   ./test/run_regress.sh full         # Every file in test/sql
#   ./test/run_regress.sh <test_name>  # Specific test(s)
#   ./test/run_regress.sh --serial ... # one test after another
#   ./test/run_regress.sh --template-only  # build the template, run nothing
#   REGRESS_TEMPLATE=<name> ...        # the template's name (default
#                                      # contrib_regression_template)
#   ./test/run_regress.sh --jobs N ... # N at once (default: REGRESS_JOBS or 4)

set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/pdb-env.sh"
CONTAINER="$PDB_CONTAINER"
DB="contrib_regression"
TEMPLATE="${REGRESS_TEMPLATE:-contrib_regression_template}"
TEMPLATE_ONLY=0
JOBS="${REGRESS_JOBS:-4}"
while [ $# -gt 0 ]; do
    case "$1" in
        --serial) JOBS=1; shift ;;
        --template-only) TEMPLATE_ONLY=1; shift ;;
        --jobs) JOBS="$2"; shift 2 ;;
        --jobs=*) JOBS="${1#--jobs=}"; shift ;;
        *) break ;;
    esac
done
case "$JOBS" in ''|*[!0-9]*|0) echo "run_regress: --jobs takes a positive number" >&2; exit 2 ;; esac
SCHEDULE="${1:-main}"

# Tests run N at once (--jobs, default 4), each still in a database of its
# own (below).  A parallel worker's databases are contrib_regression_w<k>
# and _w<k>b, used in turn; worker 0 runs the SHARED_TESTS below first,
# one after another in contrib_regression, before it takes from the queue
# with the others: each touches something every database shares, or
# reconnects to contrib_regression by name.  ALONE_TESTS run after every
# worker is done, one after another in contrib_regression, with nothing
# else on the cluster.
# --serial runs everything in order in contrib_regression.
SHARED_TESTS=(
    "plexaridb_enterprise_capabilities:drops and recreates the pdb_graph_* roles other RBAC tests use"
    "plexaridb_graph_store:creates and drops a role"
    "plexaridb_edge_cases:creates and drops roles"
    "plexaridb_license_check:creates and drops roles"
    "plexaridb_rbac:creates, switches to and drops a role"
    "plexaridb_graph_tam_skeleton:creates and drops roles"
    "plexaridb_cypher_correlated_anchor:reconnects to contrib_regression by name"
)
# A test that counts the backend's planner runs (planner_runs) counts every
# planning, and a role created, altered or dropped in any database -- the
# other tests do it all the time -- leaves the backend's kept plans to be
# planned again: a count read beside them moves by chance.  So these run
# alone.  Each also touches what every database shares, as a shared test
# does (scripts/check-planner-count-alone.sh holds the list to the tests).
ALONE_TESTS=(
    "plexaridb_count_store:counts planner runs; creates and drops a role"
    "plexaridb_cypher_expand_cache:counts planner runs"
    "plexaridb_tenant_isolation:counts planner runs; creates, switches to and drops tenant roles"
)
# The longest tests (measured) start first, so none is left running alone
# at the end; the rest keep the schedule's order.
LONG_TESTS="plexaridb_cypher_dos_guards
plexaridb_delta_overflow plexaridb_leiden_scale plexaridb_count_pushdown
plexaridb_node_props plexaridb_csr_planner_estimates
plexaridb_cypher_bolt_lit_params plexaridb_csr_primitives
plexaridb_leiden_parallel"

# Every test runs in a database of its own, cloned from a template built
# once per run: a test's setup, its cleanup and its sequences reach only
# itself, so no test's result depends on another's leftovers or on the
# order they run in.  A dropped database gives its delta slot back at once
# (the store's DROP DATABASE hook), so the churn does not fill the slot
# pool.

# Step 1: the template -- the extension, its modules and enterprise,
# installed once.
ENTERPRISE="${PDB_REGRESS_ENTERPRISE:-}"
if [ -z "$ENTERPRISE" ]; then
    if [ -d "$ROOT/enterprise" ]; then ENTERPRISE=1; else ENTERPRISE=0; fi
fi
template_started=$SECONDS
# Where the server's log of this run begins, for the failure archive: a
# server the gate starts logs to /tmp/postgres.log in its container (its
# size now is the offset), a compose container to its standard error,
# which docker logs reads from this time.
log_since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
log_offset=$(docker exec "$CONTAINER" sh -c 'stat -c %s /tmp/postgres.log 2>/dev/null' || true)
psqlc() { docker exec "$CONTAINER" psql -U postgres -X -q "$@"; }
[ "$TEMPLATE_ONLY" = 1 ] ||
    psqlc -d postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE);" >/dev/null 2>&1 || true
psqlc -d postgres -c "ALTER DATABASE $TEMPLATE WITH ALLOW_CONNECTIONS true;" >/dev/null 2>&1 || true
psqlc -d postgres -c "ALTER DATABASE $TEMPLATE WITH IS_TEMPLATE false;" >/dev/null 2>&1 || true
psqlc -d postgres -c "DROP DATABASE IF EXISTS $TEMPLATE WITH (FORCE);" >/dev/null 2>&1
# A fixed collation (code-point order), so expected output does not depend
# on the host's locale; every clone inherits it (check-regress-locale.sh).
if ! psqlc -d postgres -c "CREATE DATABASE $TEMPLATE TEMPLATE template0 LOCALE 'C.UTF-8';" >/dev/null 2>&1; then
    echo "run_regress: could not create $TEMPLATE with locale C.UTF-8" >&2
    exit 1
fi
# Before the extensions: CREATE EXTENSION installs into the session's
# first search_path schema, and the modules' functions resolve pgcrypto
# there.  A clone does not copy this setting; the loop sets it again.
psqlc -d postgres -c "ALTER DATABASE $TEMPLATE SET search_path = plexaridb, public, pg_catalog;" >/dev/null 2>&1
psqlc -d "$TEMPLATE" -c "CREATE EXTENSION plexaridb;" >/dev/null 2>&1
psqlc -d "$TEMPLATE" -c "CREATE EXTENSION IF NOT EXISTS pgcrypto;" >/dev/null 2>&1
psqlc -d "$TEMPLATE" -c "CREATE EXTENSION IF NOT EXISTS pg_trgm;" >/dev/null 2>&1
# (Skip module loading for 'destructive' schedule — those tests DROP/recreate extension)
if [[ "${SCHEDULE}" != "destructive" ]]; then
    # CREATE EXTENSION created the default modules' objects.  The optional
    # modules are loaded here: what ships opt-in is still tested.
    PDB_OPTIONAL_MODULES=all \
        "$ROOT"/scripts/load_runtime_modules.sh "$CONTAINER" "$TEMPLATE" >/dev/null
    # The audit log is created on first use and belongs to the database.
    # The tests read and write it from their first statement, and the
    # enterprise extension attaches its hash chain to the log it finds.
    psqlc -d "$TEMPLATE" -v ON_ERROR_STOP=1 -c "SELECT plexaridb.pdb_audit_log_create();" >/dev/null
    # Enterprise (BSL 1.1) — installed exactly like a customer would,
    # via CREATE EXTENSION plexaridb_enterprise.  This exercises the
    # .control's `requires = 'plexaridb'` line, the .so's ABI handshake at
    # _PG_init, and the SQL bundle in one shot.  A failed install stops the
    # run: an enterprise .so built against another ABI version refuses to
    # load (plexaridb_abi.h), and every enterprise test would fail for it.
    # The public tree carries no enterprise/ (core only): there the template
    # has no enterprise extension and the enterprise schedule is not run.
    # PDB_REGRESS_ENTERPRISE=0 runs the private tree the same way.
    if [ "$ENTERPRISE" = 1 ] && ! ent_err=$(psqlc -d "$TEMPLATE" -v ON_ERROR_STOP=1 -c "CREATE EXTENSION plexaridb_enterprise;" 2>&1); then
        echo "run_regress: plexaridb_enterprise did not install in $TEMPLATE:" >&2
        echo "$ent_err" >&2
        echo "run_regress: build and install it (make enterprise enterprise-install)" >&2
        exit 1
    fi
fi
# The graph tables are analyzed by autovacuum once enough of them changed,
# at a moment no test chooses: a plan a test asserts would follow whatever
# that ANALYZE sampled.  So autovacuum passes them by in every clone, and a
# test plans from the statistics it makes itself (an ANALYZE of its own),
# or from none (check-plan-tests-pin-statistics.sh).
# The extension's other tables are passed by as well: a vacuum or an ANALYZE
# that changes a table's page or row counts invalidates the plans that read
# it, and a test that counts planner runs would count the planning again.
if ! psqlc -d "$TEMPLATE" -v ON_ERROR_STOP=1 -c "DO \$\$
DECLARE r regclass;
BEGIN
    FOR r IN SELECT c.oid::regclass FROM pg_class c JOIN pg_am a ON a.oid = c.relam
             WHERE a.amname = 'pdb_graph_am'
             UNION
             SELECT c.oid::regclass FROM pg_class c
               JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = c.oid
                               AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
               JOIN pg_extension e ON e.oid = d.refobjid
              WHERE e.extname LIKE 'plexaridb%' AND c.relkind = 'r'
             UNION
             SELECT c.oid::regclass FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
              WHERE n.nspname = 'plexaridb' AND c.relkind = 'r'
    LOOP
        EXECUTE format('ALTER TABLE %s SET (autovacuum_enabled = off)', r);
    END LOOP;
END \$\$;" >/dev/null 2>&1; then
    echo "run_regress: could not turn autovacuum off on $TEMPLATE's extension tables" >&2
    exit 1
fi
# The library that built the template, as its comment: a database cloned
# from it later compares the stamp with the library installed then
# (scripts/ci/library-id.sh), and refuses a template another build made.
if ! lib_id=$(docker exec "$CONTAINER" sh /plexaridb/scripts/ci/library-id.sh) ||
   ! psqlc -d postgres -v ON_ERROR_STOP=1 \
        -c "COMMENT ON DATABASE $TEMPLATE IS 'plexaridb library $lib_id';" >/dev/null 2>&1; then
    echo "run_regress: could not stamp $TEMPLATE with the installed library" >&2
    exit 1
fi
# No session may hold the template while it is cloned, a janitor included.
psqlc -d postgres -c "ALTER DATABASE $TEMPLATE WITH IS_TEMPLATE true ALLOW_CONNECTIONS false;" >/dev/null 2>&1
echo "run_regress: template built in $((SECONDS - template_started))s"
[ "$TEMPLATE_ONLY" = 1 ] && exit 0

# Step 2: Determine which tests to run
case "$SCHEDULE" in
    all)
        TESTS=""
        scheds="main hardening extended cypher_extra algorithms features"
        [ "$ENTERPRISE" = 1 ] && scheds="$scheds enterprise"
        for sched in $scheds; do
            sched_file="$ROOT/test/schedule/${sched}.schedule"
            [ -f "$sched_file" ] && TESTS="$TESTS $(grep '^test:' "$sched_file" | sed 's/^test: *//')"
        done
        ;;
    full)
        TESTS=$(ls "$ROOT"/test/sql/*.sql | xargs -I{} basename {} .sql | sort | tr '\n' ' ')
        ;;
    main|hardening|extended|destructive|cypher_extra|algorithms|features|enterprise)
        sched_file="$ROOT/test/schedule/${SCHEDULE}.schedule"
        TESTS=$(grep '^test:' "$sched_file" | sed 's/^test: *//' | tr '\n' ' ')
        ;;
    *)
        TESTS="$*"
        ;;
esac

# REGRESS_ALONE=skip leaves the ALONE_TESTS out of the run and
# REGRESS_ALONE=only runs just them: a runner that shares the server with
# other suites (the gate runs its steps side by side) runs the rest beside
# them, and these once nothing else is on the server.
case "${REGRESS_ALONE:-}" in
    ''|skip|only) ;;
    *) echo "run_regress: REGRESS_ALONE is skip or only" >&2; exit 2 ;;
esac
if [ -n "${REGRESS_ALONE:-}" ]; then
    alone_set=" $(printf '%s\n' "${ALONE_TESTS[@]}" | cut -d: -f1 | tr '\n' ' ') "
    kept=""
    for t in $TESTS; do
        case "$alone_set" in *" $t "*) is_alone=1 ;; *) is_alone=0 ;; esac
        if { [ "$REGRESS_ALONE" = skip ] && [ "$is_alone" = 0 ]; } ||
           { [ "$REGRESS_ALONE" = only ] && [ "$is_alone" = 1 ]; }; then
            kept="$kept $t"
        fi
    done
    TESTS=$kept
    echo "run_regress: REGRESS_ALONE=$REGRESS_ALONE"
fi
# The run's record (test/<REC>.out and .diffs).  A run of only the
# ALONE_TESTS keeps one of its own: the gate runs it on a server of its
# own beside the rest, both writing into the same test/ directory.
REC=regression
[ "${REGRESS_ALONE:-}" = only ] && REC=regression.alone

# A test still running after REGRESS_TEST_LIMIT seconds fails: its
# statements are written to the diffs and their backends ended, so a
# statement that never returns fails the run instead of holding it.
TEST_LIMIT="${REGRESS_TEST_LIMIT:-600}"
case "$TEST_LIMIT" in ''|*[!0-9]*|0) echo "run_regress: REGRESS_TEST_LIMIT takes a positive number of seconds" >&2; exit 2 ;; esac

count=$(echo $TESTS | wc -w)
[ "$JOBS" -gt "$count" ] && JOBS=$count
[ "$JOBS" -lt 1 ] && JOBS=1
echo "Running $count tests (schedule: $SCHEDULE), each in its own database, $JOBS at a time..."

# The worker lists, each test as <place in the schedule>:<name>.  Serial:
# all of them, in order, as worker 0's.  Parallel: worker 0's shared tests,
# then the queue every worker takes from (longest first), then the tests
# that run alone.
shared_list=()
queue_list=()
alone_list=()
shared_names=" $(printf '%s\n' "${SHARED_TESTS[@]}" | cut -d: -f1 | tr '\n' ' ') "
alone_names=" $(printf '%s\n' "${ALONE_TESTS[@]}" | cut -d: -f1 | tr '\n' ' ') "
n=0
for t in $TESTS; do
    n=$((n + 1))
    if [ "$JOBS" -eq 1 ]; then
        shared_list+=("$n:$t")
    else
        case "$alone_names" in
            *" $t "*) alone_list+=("$n:$t"); continue ;;
        esac
        case "$shared_names" in
            *" $t "*) shared_list+=("$n:$t") ;;
            *) queue_list+=("$n:$t") ;;
        esac
    fi
done
if [ "$JOBS" -gt 1 ]; then
    long=()
    rest=()
    for item in "${queue_list[@]}"; do
        case " $(echo $LONG_TESTS) " in
            *" ${item#*:} "*) long+=("$item") ;;
            *) rest+=("$item") ;;
        esac
    done
    queue_list=()
    for l in $LONG_TESTS; do
        for item in "${long[@]}"; do [ "${item#*:}" = "$l" ] && queue_list+=("$item"); done
    done
    queue_list+=("${rest[@]}")
fi

# Step 3: Run pg_regress, one test per fresh clone.
# /plexaridb is the host bind-mount (docker-compose: .:/plexaridb), so
# /plexaridb/test/sql + /plexaridb/test/expected always reflect the
# current host files.  Results write back to /plexaridb/test/results which
# maps to host test/results/.  pg_regress writes regression.diffs and
# regression.out per invocation; the loop gathers them into the paths a
# single run would have written, and prints pg_regress's own summary.
docker exec "$CONTAINER" mkdir -p /plexaridb/test/results 2>/dev/null || true
started=$SECONDS
set +e
docker exec -i "$CONTAINER" bash -s -- "$DB" "$TEMPLATE" "$JOBS" "$TEST_LIMIT" "$REC" "${shared_list[@]}" -- "${queue_list[@]}" -- "${alone_list[@]}" <<'LOOP'
DB=$1; TEMPLATE=$2; JOBS=$3; LIMIT=$4; REC=$5; shift 5
shared=(); queue=(); alone=(); sep=0
for a in "$@"; do
    if [ "$a" = "--" ]; then sep=$((sep + 1)); continue; fi
    case $sep in
        0) shared+=("$a") ;;
        1) queue+=("$a") ;;
        *) alone+=("$a") ;;
    esac
done
REG=/usr/lib/postgresql/16/lib/pgxs/src/test/regress/pg_regress
cd /plexaridb/test
rm -f "$REC.diffs" "$REC.out"
work=/tmp/run_regress.d
rm -rf "$work"; mkdir -p "$work/diffs"
n_all=$(( ${#shared[@]} + ${#queue[@]} + ${#alone[@]} ))

# A DROP DATABASE waits for a checkpoint: brief on a quiet server, but
# seconds beside the gate's other steps, whose writes the checkpoint
# flushes.  So a parallel worker drops the database a test used in the
# background (drop_later) and runs its next test in the other of its two
# databases; a database's clone waits for its own drop, so a worker has at
# most one drop pending and holds at most two delta slots.
declare -A dropping=()
drop_later() {
    psql -U postgres -X -q -d postgres -c "DROP DATABASE IF EXISTS $1 WITH (FORCE);" >/dev/null 2>&1 &
    dropping[$1]=$!
}
drop_wait() {
    if [ -n "${dropping[$1]:-}" ]; then wait "${dropping[$1]}"; unset "dropping[$1]"; fi
}

# One test in a fresh clone named $db; pg_regress writes into $outdir (the
# test directory itself when serial, a directory per worker otherwise).
# With $5 set, the database is dropped in the background after the test.
run_one() {
    local w=$1 item=$2 db=$3 outdir=$4 later=${5:-} n t out line rc
    local t0 t1 t2
    n=${item%%:*}; t=${item#*:}
    t0=$(date +%s%N)
    drop_wait "$db"
    psql -U postgres -X -q -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE);" >/dev/null 2>&1
    t1=$(date +%s%N)
    psql -U postgres -X -q -d postgres -c "CREATE DATABASE $db TEMPLATE $TEMPLATE;" >/dev/null 2>&1
    psql -U postgres -X -q -d postgres -c "ALTER DATABASE $db SET search_path = plexaridb, public, pg_catalog;" >/dev/null 2>&1
    t2=$(date +%s%N)
    printf '%s %s %s\n' "$t" $(( (t1 - t0) / 1000000 )) $(( (t2 - t1) / 1000000 )) >> "$work/clone_ms.$w"
    out=$(timeout -k 10 "$LIMIT" $REG --dbname="$db" --inputdir=/plexaridb/test --outputdir="$outdir" \
               --bindir=/usr/lib/postgresql/16/bin --use-existing "$t" 2>&1)
    rc=$?
    line=$(printf '%s\n' "$out" | grep -E '^(not )?ok [0-9]+' | head -1)
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        line="not ok 1 - $t (still running after ${LIMIT}s)"
        {
            echo "=== $t: still running after ${LIMIT}s; its statements, then their backends ended:"
            psql -U postgres -X -d postgres -c "SELECT pid, state, wait_event_type, wait_event,
                    now() - query_start AS running, left(query, 300) AS query
                FROM pg_stat_activity WHERE datname = '$db' AND pid <> pg_backend_pid()"
            psql -U postgres -X -q -d postgres -Atc "SELECT pg_terminate_backend(pid)
                FROM pg_stat_activity WHERE datname = '$db' AND pid <> pg_backend_pid()" >/dev/null
        } >> "$work/diffs/$n" 2>&1
    elif [ -z "$line" ]; then
        line="not ok 1 - $t (pg_regress did not run it)"
        printf '%s\n' "$out" >> "$work/diffs/$n"
    fi
    case "$line" in
        "not ok"*) [ -f "$outdir/regression.diffs" ] && cat "$outdir/regression.diffs" >> "$work/diffs/$n" ;;
    esac
    if [ "$outdir" != /plexaridb/test ] && [ -f "$outdir/results/$t.out" ]; then
        cp "$outdir/results/$t.out" /plexaridb/test/results/
    fi
    # renumber pg_regress's per-run "1" to the test's place in the run
    line=$(printf '%s\n' "$line" | sed -E "s/^((not )?ok) +1( +)/\1 $n\3/")
    printf '%s\n' "$line"
    printf '%s\t%s\n' "$n" "$line" >> "$work/lines.$w"
    rm -f "$outdir/regression.diffs" "$outdir/regression.out"
    [ -n "$later" ] && drop_later "$db"
    return 0
}

if [ "$JOBS" -le 1 ]; then
    for item in "${shared[@]}" "${queue[@]}"; do
        run_one 0 "$item" "$DB" /plexaridb/test
    done
else
    printf '%s\n' "${queue[@]}" > "$work/queue"
    # The next test off the queue, under a lock every worker shares.
    next_item() {
        flock "$work/queue.lock" sh -c 'head -n1 "$1"; sed -i 1d "$1"' _ "$work/queue"
    }
    # Worker k's two databases are contrib_regression_w<k> and _w<k>b;
    # worker 0 runs the shared tests in contrib_regression first.
    worker() {
        local k=$1 item outdir="$work/out$1" i=0
        local -a dbs=("${DB}_w$k" "${DB}_w${k}b")
        mkdir -p "$outdir/results"
        if [ "$k" -eq 0 ]; then
            for item in "${shared[@]}"; do run_one "$k" "$item" "$DB" "$outdir"; done
        fi
        while item=$(next_item); [ -n "$item" ]; do
            run_one "$k" "$item" "${dbs[$i]}" "$outdir" later
            i=$((1 - i))
        done
        drop_wait "${dbs[0]}"; drop_wait "${dbs[1]}"
        return 0
    }
    for k in $(seq 0 $((JOBS - 1))); do worker "$k" & done
    wait
    # with every worker done, nothing else is on the cluster
    for item in "${alone[@]}"; do run_one 0 "$item" "$DB" "$work/out0"; done
fi
psql -U postgres -X -q -d postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE);" >/dev/null 2>&1

# Where the time outside the tests went: each test's database dropped (a
# DROP DATABASE waits for a checkpoint) and cloned.
cat "$work"/clone_ms.* 2>/dev/null | awk '{d += $2; c += $3; n++}
    END {if (n) printf "run_regress: dropping databases %ds, cloning %ds, over %d tests\n", d/1000, c/1000, n}'

# The run's record in the schedule's order, whatever order tests ended in.
cat "$work"/lines.* 2>/dev/null | sort -n -k1,1 | cut -f2- > /tmp/run_regress.out
: > /tmp/run_regress.diffs
for f in $(ls "$work/diffs" | sort -n); do cat "$work/diffs/$f" >> /tmp/run_regress.diffs; done
n=$(grep -cE '^(not )?ok' /tmp/run_regress.out)
failed=$(grep -c '^not ok' /tmp/run_regress.out)
# A test with no line (its worker was stopped, or the run was cut short
# behind a test that would not end) is named and fails, so none goes
# unreported.
if [ "$n" -ne "$n_all" ]; then
    echo "# $((n_all - n)) of $n_all tests left no result"
    for item in "${shared[@]}" "${queue[@]}" "${alone[@]}"; do
        grep -qE "^(not )?ok +${item%%:*} +- +${item#*:}( |\$)" /tmp/run_regress.out && continue
        echo "not ok ${item%%:*} - ${item#*:} (left no result)" | tee -a /tmp/run_regress.out
    done
    failed=$((failed + n_all - n))
fi
echo "1..$n_all"
if [ "$failed" -eq 0 ]; then
    echo "# All $n_all tests passed."
    echo "# All $n_all tests passed." >> /tmp/run_regress.out
else
    echo "# $failed of $n_all tests failed."
    echo "# $failed of $n_all tests failed." >> /tmp/run_regress.out
    cp /tmp/run_regress.diffs "$REC.diffs"
    echo "# The differences that caused some tests to fail can be viewed in the file \"/plexaridb/test/$REC.diffs\"."
fi
cp /tmp/run_regress.out "$REC.out"
[ "$failed" -eq 0 ]
LOOP
rc=$?
set -e
echo "run_regress: $count tests in $((SECONDS - started))s, $JOBS at a time"

# Step 4: on failure, ARCHIVE the diff before the next run overwrites it.
#
# pg_regress writes regression.diffs to a fixed path, so a second run
# overwrites the first run's diff.  An intermittent failure may not happen
# again, so its diff may be the only record of it.
#
# Archives are timestamped, gitignored (test/regression.* and
# test/results/ both are), and cost nothing on a green run.
if [ "$rc" -ne 0 ]; then
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    archive="test/failures/$stamp"
    docker exec "$CONTAINER" mkdir -p "/plexaridb/$archive" 2>/dev/null || true
    for f in "$REC.diffs" "$REC.out"; do
        docker exec "$CONTAINER" sh -c \
            "[ -f /plexaridb/test/$f ] && cp /plexaridb/test/$f /plexaridb/$archive/" \
            2>/dev/null || true
    done
    # The .out files of tests that actually failed, named by regression.out.
    docker exec "$CONTAINER" sh -c "
        grep -oE '^not ok [0-9]+ +- +[a-z0-9_]+' /plexaridb/test/$REC.out 2>/dev/null \
        | awk '{print \$NF}' \
        | while read -r t; do
            [ -f \"/plexaridb/test/results/\$t.out\" ] &&
                cp \"/plexaridb/test/results/\$t.out\" \"/plexaridb/$archive/\"
          done" 2>/dev/null || true
    # The server's log lines of this run: a failure the diff shows may have
    # its cause only there, and the server can be gone by the time anyone
    # looks (the gate removes its own).
    if [ -n "$log_offset" ]; then
        docker exec "$CONTAINER" sh -c \
            "tail -c +$((log_offset + 1)) /tmp/postgres.log > /plexaridb/$archive/server.log" \
            2>/dev/null || true
    else
        docker logs --since "$log_since" "$CONTAINER" 2>&1 |
            docker exec -i "$CONTAINER" sh -c "cat > /plexaridb/$archive/server.log" \
            2>/dev/null || true
    fi
    echo ""
    echo "run_regress: failure artifacts archived to $archive/"
    echo "run_regress: (timestamped, so a re-run cannot overwrite them)"
fi

exit "$rc"
