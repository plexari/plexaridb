#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Multi-PG-version build matrix — local.
#
# Builds plexaridb against PG 15, 16, 17, 18 -- every supported version
# (PG 14 has no security_invoker views, which the graph's views need) --
# using the existing
# docker/Dockerfile.pgN images.  Per version: cold build, install,
# CREATE EXTENSION, then the real main pg_regress
# schedule and every test that installs pgvector, each test in a
# database of its own.  Not a smoke test — a
# version that builds and loads but fails the suite fails here.  The last
# entry is PostgreSQL 16 built with assertions (docker/Dockerfile.pg16-cassert):
# there a failed assertion anywhere in the schedule fails the entry too,
# and the isolation specs and the TAP tests run after the schedule.
#
# This script is the ONE instrument: .github/workflows/cross-version.yml
# runs exactly this, one version per job.  Keep it that way: a workflow
# with a weaker check of its own would make the local command and the CI
# command prove different things under the same name.
#
# Exits non-zero if any version reports anything other than pass,
# including skip-no-dockerfile: a version listed but unbuilt is a
# failure, not a silent omission.
#
# Usage:
#   bash scripts/ci/build-matrix.sh           # every supported version
#   bash scripts/ci/build-matrix.sh 15 17     # subset
#   bash scripts/ci/build-matrix.sh 16-cassert   # the assertion build alone
#
# pgvector is covered at two points, on purpose.  The packaged images
# install the release the PostgreSQL package archive carries on the day
# they are built, which is what a user who installs pgvector today gets.
# The assertion image builds the release its Dockerfile names
# (PGVECTOR_VERSION), the oldest one tested: an entry whose pgvector is
# older than that release fails.  The two points are one release when
# the archive carries the named one.  pgvector's defaults and limits
# differ between releases, so the tests that install it run on every
# entry, and each entry prints the release it ran on.
#
# Output: one section per version + summary table at end.
#
# Versions run one after another, to keep CPU and disk pressure
# manageable; most of each version's time is the cold build.
#
# No external deps.  Uses docker + bash.

set -u

# One long run at a time on this host (scripts/with-host-lock.sh).
if [ -z "${PDB_HOST_LOCK_HELD:-}" ]; then
    exec bash "$(dirname "$0")/../with-host-lock.sh" bash "$0" "$@"
fi

cd "$(dirname "$0")/../.."

if [ $# -gt 0 ]; then
    VERSIONS="$@"
else
    VERSIONS="15 16 17 18"
    # After the versions, the variant images: PostgreSQL 16 built with
    # assertions, under which a failed Assert() in the server or in the
    # extension stops the backend with a TRAP line.  The packaged builds
    # compile assertions out.
    VERSIONS="$VERSIONS 16-cassert"
fi

declare -A RESULT
declare -A PGVECTOR
PGVECTOR_OLDEST=$(sed -n 's/^ARG PGVECTOR_VERSION=//p' docker/Dockerfile.pg16-cassert)
if [ -z "$PGVECTOR_OLDEST" ]; then
    echo "docker/Dockerfile.pg16-cassert names no PGVECTOR_VERSION, the oldest pgvector release tested" >&2
    exit 1
fi

echo "============================================================"
echo "Multi-PG-version build matrix"
echo "============================================================"
echo "Versions: $VERSIONS"
echo

for V in $VERSIONS; do
    echo "============================================================"
    echo "PostgreSQL $V"
    echo "============================================================"

    DOCKERFILE="docker/Dockerfile.pg${V}"
    if [ ! -f "$DOCKERFILE" ]; then
        echo "  SKIP — $DOCKERFILE not found"
        RESULT[$V]="skip-no-dockerfile"
        continue
    fi

    IMAGE="plexaridb-build-test:pg${V}"

    # Build the image
    echo "[1/3] Building image $IMAGE ..."
    if ! docker build -q -f "$DOCKERFILE" -t "$IMAGE" . > /tmp/build-pg${V}.log 2>&1; then
        echo "  FAIL — image build error"
        echo "  --- last 20 lines of build log ---"
        tail -20 /tmp/build-pg${V}.log | sed 's/^/  /'
        RESULT[$V]="fail-image-build"
        continue
    fi
    echo "  done"

    # Build the extension inside the image
    echo "[2/3] Building plexaridb.so against PG $V ..."
    if ! docker run --rm -v "$PWD:/src:ro" "$IMAGE" bash -c '
        cp -r /src /tmp/src && cd /tmp/src && make clean && make 2>&1
    ' > /tmp/extbuild-pg${V}.log 2>&1; then
        echo "  FAIL — extension build error"
        tail -20 /tmp/extbuild-pg${V}.log | sed 's/^/  /'
        RESULT[$V]="fail-ext-build"
        continue
    fi
    SIZE=$(grep -oE "plexaridb.so" /tmp/extbuild-pg${V}.log | wc -l)
    echo "  done"

    # Run main tests in a throwaway container
    
    CONTAINER="plexaridb-matrix-pg${V}-$$"
    # --init: the server is not process 1, so the processes a TAP test
    # orphans when it kills its own cluster are not adopted by this
    # server, which would count each as a crashed child and restart.
    if ! docker run -d --init --name "$CONTAINER" \
        --shm-size 1gb \
        -e POSTGRES_PASSWORD=test -e POSTGRES_DB=plexaridb \
        -v "$PWD:/src:ro" \
        "$IMAGE" > /dev/null 2>&1; then
        echo "  FAIL — container start error"
        RESULT[$V]="fail-container"
        continue
    fi

    # Wait for PG to be ready (max 30s)
    READY=0
    for i in $(seq 1 30); do
        if docker exec "$CONTAINER" pg_isready -U postgres > /dev/null 2>&1; then
            READY=1
            break
        fi
        sleep 1
    done

    if [ "$READY" != "1" ]; then
        echo "  FAIL — PG never became ready"
        docker rm -f "$CONTAINER" > /dev/null 2>&1
        RESULT[$V]="fail-pg-startup"
        continue
    fi

    # Cold-build install + CREATE EXTENSION + the real main pg_regress
    # schedule per version.
    # make clean first: /src carries the dev tree's PG-16 objects, and an
    # incremental install would link (and install) the wrong-version .so.
    # Cold-build is the whole point of the matrix.
    echo "[3/3] Cold-build install + CREATE EXTENSION + main pg_regress schedule ..."
    docker exec "$CONTAINER" bash -c '
        cp -r /src /tmp/src
        cd /tmp/src
        make clean > /dev/null 2>&1
        make install > /tmp/install.log 2>&1
        psql -U postgres -c "ALTER SYSTEM SET shared_preload_libraries = '"'"'plexaridb'"'"'" > /dev/null
    ' > /tmp/test-pg${V}.log 2>&1

    # The janitor is off, as in the dev container (docker-compose.yml): the
    # suites drive their own store rebuilds, and a janitor rebuild between
    # two steps holds the build lock, so the test's own build returns false
    # ("another build ... was skipped") on whichever version's timing lines
    # up.  The setting is written to postgresql.auto.conf here, before the
    # restart that loads the library: ALTER SYSTEM refuses a plexaridb.*
    # parameter until the library is loaded, so it cannot set this one.
    # Prepared transactions are on as well, as there: the main schedule
    # prepares one.  The buffer of pending writes has the dev container's
    # capacity, a quarter of the default: the tests that fill it write in
    # proportion to it, and on the assertion build the default takes
    # them several times as long.
    # Memory and planner settings are the dev container's too
    # (docker-compose.yml): the tests were written against the plans those
    # give, and with the stock settings some of their statements run for
    # minutes on the assertion build.  The container gets shared memory
    # to match, for the parallel workers.
    # The restart below checks it.
    docker exec "$CONTAINER" bash -c '
        echo "plexaridb.csr_janitor_enabled = '"'"'off'"'"'" >> "$(psql -U postgres -Atc "SHOW data_directory")/postgresql.auto.conf"
        echo "max_prepared_transactions = 8" >> "$(psql -U postgres -Atc "SHOW data_directory")/postgresql.auto.conf"
        conf="$(psql -U postgres -Atc "SHOW data_directory")/postgresql.auto.conf"
        echo "plexaridb.delta_capacity = 250000" >> "$conf"
        echo "shared_buffers = 1GB" >> "$conf"
        echo "work_mem = 64MB" >> "$conf"
        echo "maintenance_work_mem = 1GB" >> "$conf"
        echo "effective_cache_size = 4GB" >> "$conf"
        echo "random_page_cost = 1.1" >> "$conf"
        echo "max_parallel_workers_per_gather = 4" >> "$conf"
        echo "max_parallel_workers = 8" >> "$conf"
    ' >> /tmp/test-pg${V}.log 2>&1

    # The delta-slot shmem pool initializes at preload; without it every
    # write warns and the regress output diverges on noise.
    docker restart "$CONTAINER" > /dev/null 2>&1
    READY=0
    for i in $(seq 1 30); do
        if docker exec "$CONTAINER" pg_isready -U postgres > /dev/null 2>&1; then
            READY=1; break
        fi
        sleep 1
    done
    if [ "$READY" != "1" ]; then
        echo "  FAIL — PG restart after preload config"
        docker rm -f "$CONTAINER" > /dev/null 2>&1
        RESULT[$V]="fail-preload-restart"
        echo
        continue
    fi
    JANITOR=$(docker exec "$CONTAINER" psql -U postgres -Atc "SHOW plexaridb.csr_janitor_enabled" 2>&1)
    if [ "$JANITOR" != "off" ]; then
        echo "  FAIL — plexaridb.csr_janitor_enabled is '$JANITOR' after the restart, not off"
        docker rm -f "$CONTAINER" > /dev/null 2>&1
        RESULT[$V]="fail-janitor-on"
        echo
        continue
    fi

    # Each test of the schedule runs in its own database, cloned from this
    # template, as test/run_regress.sh runs it: the tests assume an empty
    # graph and leave theirs behind.
    #
    # The script below is one single-quoted string: a quote inside it ends
    # the string, so the locale goes to createdb as an option, not as a
    # quoted SQL literal.
    docker exec "$CONTAINER" bash -c '
        cd /tmp/src
        psql -U postgres -c "DROP DATABASE IF EXISTS contrib_regression_template" > /dev/null
        createdb -U postgres --template=template0 --locale=C.UTF-8 contrib_regression_template > /dev/null
        psql -U postgres -c "ALTER DATABASE contrib_regression_template SET search_path = plexaridb, public, pg_catalog" > /dev/null
        psql -U postgres -d contrib_regression_template -c "CREATE EXTENSION plexaridb;" 2>&1 | tail -1
        # WITH SCHEMA plexaridb explicitly — without it the schema comes
        # from the ALTER DATABASE search_path above running first, putting
        # plexaridb at the head of the path CREATE EXTENSION resolves
        # against, and the same two lines in the other order silently
        # break every pgcrypto-backed function. Order-dependent
        # correctness is the bug; the explicit schema is the fix.
        psql -U postgres -d contrib_regression_template -c "CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA plexaridb;" > /dev/null 2>&1
        psql -U postgres -d contrib_regression_template -c "CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA plexaridb;" > /dev/null 2>&1
    ' > /tmp/test-pg${V}.log 2>&1

    if ! grep -q "CREATE EXTENSION" /tmp/test-pg${V}.log; then
        echo "  FAIL — CREATE EXTENSION error"
        tail -20 /tmp/test-pg${V}.log | sed 's/^/  /'
        RESULT[$V]="fail-create-extension"
        docker rm -f "$CONTAINER" > /dev/null 2>&1
        echo
        continue
    fi

    # The audit log is created on first use and belongs to the database.
    # The main schedule's tests read it without enabling auditing first.
    docker exec "$CONTAINER" psql -U postgres -d contrib_regression_template \
        -c "SELECT plexaridb.pdb_audit_log_create();" > /dev/null 2>&1

    # The isolation specs and the TAP tests are not run per version: they
    # exercise concurrency and server lifecycle, which do not depend on
    # the version, and the local gate runs them on the dev container's
    # PostgreSQL 16; the main schedule is the per-version compatibility
    # signal.  The assertion build runs both after its main schedule
    # (below), since that server checks what the packaged one does not.
    # A clone does not copy the template's search_path setting, so each
    # one gets it again.  A server that dies under a test (a failed
    # assertion, on the image built with them) is waited for, so the tests
    # after it still run, and its TRAP lines are printed below.
    docker exec "$CONTAINER" bash -c '
        PGR=$(find /usr/lib/postgresql -name pg_regress | head -1)
        cd /tmp/src/test
        failed=0; total=0
        db=contrib_regression
        : > /tmp/regression.diffs
        # After the main schedule, each test that installs pgvector and is
        # not in it already: the test files say so with one line, which
        # scripts/check-pgvector-versions.sh holds them to.
        main=$(grep "^test:" schedule/main.schedule | cut -d: -f2)
        with_pgvector=$(grep -lE "^CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;" sql/*.sql \
            | sed -e "s|^sql/||" -e "s|\.sql\$||")
        also=$(for v in $with_pgvector; do case " $(echo $main) " in *" $v "*) ;; *) echo "$v" ;; esac; done)
        for t in $main $also; do
            total=$((total + 1))
            for i in $(seq 1 60); do pg_isready -U postgres -q && break; sleep 1; done
            # The clone takes the locale of the template: C.UTF-8, from template0.
            psql -U postgres -X -q -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" > /dev/null 2>&1
            psql -U postgres -X -q -c "CREATE DATABASE $db TEMPLATE contrib_regression_template" > /dev/null
            psql -U postgres -X -q -c "ALTER DATABASE $db SET search_path = plexaridb, public, pg_catalog" > /dev/null
            rm -f /tmp/rgout/regression.diffs
            if ! "$PGR" --use-existing --dbname="$db" --bindir="$(pg_config --bindir)" \
                    --inputdir=. --outputdir=/tmp/rgout "$t" > /tmp/rgout.log 2>&1; then
                failed=$((failed + 1))
                echo "not ok - $t"
                cat /tmp/rgout/regression.diffs >> /tmp/regression.diffs 2>/dev/null
            fi
        done
        if [ "$failed" -eq 0 ]; then
            echo "All $total tests passed"
        else
            echo "$failed of $total tests failed"
            head -60 /tmp/regression.diffs
        fi
    ' > /tmp/regress-pg${V}.log 2>&1
    docker logs "$CONTAINER" 2>&1 | grep "^TRAP:" | sort | uniq -c > /tmp/traps-pg${V}.log
    if [ -s /tmp/traps-pg${V}.log ]; then
        echo "failed assertions (TRAP) in the server log:" >> /tmp/regress-pg${V}.log
        cat /tmp/traps-pg${V}.log >> /tmp/regress-pg${V}.log
    fi

    PGVECTOR[$V]=$(docker exec "$CONTAINER" psql -U postgres -X -Atc \
        "SELECT default_version FROM pg_available_extensions WHERE name = 'vector'" 2>/dev/null)
    if [ -z "${PGVECTOR[$V]}" ]; then
        echo "  FAIL — the image offers no pgvector, so the tests that install it proved nothing"
        RESULT[$V]="fail-no-pgvector"
    elif [ "$(printf '%s\n' "$PGVECTOR_OLDEST" "${PGVECTOR[$V]}" | sort -V | sed -n 1p)" != "$PGVECTOR_OLDEST" ]; then
        echo "  FAIL — pgvector ${PGVECTOR[$V]} is older than $PGVECTOR_OLDEST, the oldest release the tests are said to run on"
        RESULT[$V]="fail-pgvector-older-than-named"
    elif grep -qE "All [0-9]+ tests passed" /tmp/regress-pg${V}.log && [ ! -s /tmp/traps-pg${V}.log ]; then
        echo "  done — $(grep -oE 'All [0-9]+ tests passed' /tmp/regress-pg${V}.log | head -1) (main schedule and the tests that install pgvector, on pgvector ${PGVECTOR[$V]})"
        RESULT[$V]="pass"
    else
        echo "  FAIL — regress (main schedule and the tests that install pgvector, on pgvector ${PGVECTOR[$V]})"
        tail -30 /tmp/regress-pg${V}.log | sed 's/^/  /'
        RESULT[$V]="fail-regress"
    fi

    # The assertion build also runs the isolation specs and the TAP tests:
    # concurrent sessions and crash recovery reach memory the main
    # schedule's single sessions do not.  Both runners take the server
    # they find when they run inside its container.  The enterprise
    # extension is installed where the tree has it, for the specs that
    # create it.  The TAP tests start clusters of their own, whose logs
    # are files, so a failed assertion there is searched for in those.
    case "$V" in *cassert*)
        if [ "${RESULT[$V]}" = "pass" ]; then
            echo "  isolation specs and TAP tests on the assertion build ..."
            docker exec "$CONTAINER" bash -c '
                cd /tmp/src
                if [ -d enterprise ]; then make enterprise-install > /tmp/enterprise-install.log 2>&1 || echo "enterprise install failed"; fi
                export PGUSER=postgres
                export PGHOST=$(psql -U postgres -Atc "SHOW unix_socket_directories" | cut -d, -f1)
                bash scripts/ci/isolation.sh 2>&1 | grep -E "^not ok|^# |^PASS|^FAIL|enterprise install failed"
                head -c 6000 /tmp/src/test/isolation/output_iso/regression.diffs 2>/dev/null
            ' > /tmp/isolation-pg${V}.log 2>&1
            docker exec "$CONTAINER" bash -c '
                ln -sfn /tmp/src /plexaridb
                cd /tmp/src
                bash scripts/ci/tap.sh 2>&1 | grep -vE "\.\. ok"
                if grep -rl "TRAP:" /tmp/tap_ci/log > /tmp/tap-traps.txt 2>/dev/null; then
                    echo "failed assertions (TRAP) in the TAP cluster logs:"
                    cat /tmp/tap-traps.txt
                fi
            ' > /tmp/tap-pg${V}.log 2>&1
            docker logs "$CONTAINER" 2>&1 | grep "^TRAP:" | sort | uniq -c > /tmp/traps-pg${V}.log
            if ! grep -q "^PASS: Isolation tests passed" /tmp/isolation-pg${V}.log || [ -s /tmp/traps-pg${V}.log ]; then
                echo "  FAIL — isolation specs"
                tail -80 /tmp/isolation-pg${V}.log | sed "s/^/  /"
                sed "s/^/  /" /tmp/traps-pg${V}.log
                RESULT[$V]="fail-isolation"
            elif ! grep -q "^PASS: TAP tests passed" /tmp/tap-pg${V}.log || grep -q "TRAP" /tmp/tap-pg${V}.log; then
                echo "  FAIL — TAP tests"
                # Which files failed, as prove reports it; then the end of
                # each failed file's log, as the TAP runner prints it; then
                # the logs that hold a failed assertion.  The last lines of
                # the output stand in when it has none of the three.
                {
                    sed -n '/^Test Summary Report/,/^Result: /p' /tmp/tap-pg${V}.log
                    sed -n '/^FAIL: TAP tests failed/,/^failed assertions (TRAP)/p' /tmp/tap-pg${V}.log | grep -v '^failed assertions (TRAP)' | sed -n '1,300p'
                    sed -n '/^failed assertions (TRAP)/,$p' /tmp/tap-pg${V}.log
                } > /tmp/tap-report-pg${V}.log
                if [ -s /tmp/tap-report-pg${V}.log ]; then
                    sed "s/^/  /" /tmp/tap-report-pg${V}.log
                else
                    tail -30 /tmp/tap-pg${V}.log | sed "s/^/  /"
                fi
                RESULT[$V]="fail-tap"
            else
                echo "  done — $(grep -oE "All [0-9]+ tests passed" /tmp/isolation-pg${V}.log | head -1) (isolation), $(grep -oE "Files=[0-9]+, Tests=[0-9]+" /tmp/tap-pg${V}.log | head -1) (TAP)"
            fi
        fi
        ;;
    esac

    docker rm -f "$CONTAINER" > /dev/null 2>&1
    echo
done

# Summary table
echo "============================================================"
echo "Summary"
echo "============================================================"
ANY_FAIL=0
for V in $VERSIONS; do
    STATUS="${RESULT[$V]:-unknown}"
    if [ "$STATUS" = "pass" ]; then
        echo "  PG $V: ✓ pass (pgvector ${PGVECTOR[$V]:-unknown})"
    else
        echo "  PG $V: ✗ $STATUS (pgvector ${PGVECTOR[$V]:-unknown})"
        ANY_FAIL=1
    fi
done

if [ "$ANY_FAIL" = "1" ]; then
    echo
    echo "Build logs in /tmp/build-pgN.log / /tmp/extbuild-pgN.log / /tmp/test-pgN.log"
    exit 1
fi
