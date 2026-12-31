#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# runtime-image-check.sh -- a production image works on a fresh volume.
#
#   scripts/ci/runtime-image-check.sh [runtime|alpine-runtime ...]
#   scripts/ci/runtime-image-check.sh --image IMAGE
#
# Builds each target of docker/Dockerfile (both by default), starts it on a
# fresh volume with PDB_OPTIONAL_MODULES=cdc, and checks what a user gets
# from `docker run`: the extension preloaded, a node written and read back
# through Cypher, the default modules installed with the extension
# (pdb_hybrid_search answers), the audit log created, and the optional
# module the variable named loaded (pdb_cdc_poll exists).
# Then PLEXARIDB_BOLT: no Bolt server without it, an unknown value refused,
# and with "open" a server that listens, a clean stop, and a container that
# ends when its Bolt server does.
# Each container is removed after its check; the images are kept, tagged
# plexaridb-check:<target>.  With --image nothing is built: the image named
# is checked as it is.  Exit 0 when every target passes.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

given=
if [ "${1:-}" = --image ]; then
    given="${2:?--image takes an image}"
    set -- image
fi
targets=("$@")
[ ${#targets[@]} -eq 0 ] && targets=(runtime alpine-runtime)
fail=0
# Whether something accepts connections on the Bolt port, over bash's own
# TCP: the images have no network client in common.
# shellcheck disable=SC2016  # expanded in the container
bolt_answers='bash -c "exec 3<>/dev/tcp/127.0.0.1/7687" 2>/dev/null && echo yes || echo no'

for t in "${targets[@]}"; do
    img="${given:-plexaridb-check:$t}"
    name="plexaridb-check-$t-$$"
    # The build's output is kept and its end printed on failure: without it
    # the log says only which command failed, not why.
    blog=$(mktemp)
    [ -n "$given" ] || echo "=== $t: build"
    if [ -z "$given" ] && ! docker build --progress=plain -f docker/Dockerfile --target "$t" -t "$img" . >"$blog" 2>&1; then
        tail -n 40 "$blog"
        rm -f "$blog"
        echo "FAIL: $t does not build"; fail=1; continue
    fi
    rm -f "$blog"
    echo "=== $t: start on a fresh volume"
    docker run -d --name "$name" -e POSTGRES_PASSWORD=check -e PDB_OPTIONAL_MODULES=cdc "$img" >/dev/null
    # ready once the first init has finished and the server restarted
    ok=0
    for _ in $(seq 1 120); do
        sleep 1
        if docker logs "$name" 2>&1 | grep -c "PostgreSQL init process complete; ready for start up" >/dev/null &&
           docker exec "$name" pg_isready -U postgres -q 2>/dev/null; then
            ok=1; break
        fi
    done
    q() { docker exec "$name" psql -U postgres -d postgres -X -At -v ON_ERROR_STOP=1 -c "$1" 2>&1; }
    check() {
        local what=$1 got=$2 want=$3
        if [ "$got" = "$want" ]; then echo "  ok: $what"; else echo "  FAIL: $what: got '$got', want '$want'"; fail=1; fi
    }
    if [ $ok -ne 1 ]; then
        echo "FAIL: $t did not finish its first init"; docker logs "$name" 2>&1 | tail -20; fail=1
    else
        check "the extension is preloaded" "$(q "SELECT 'plexaridb' = ANY(string_to_array(current_setting('shared_preload_libraries'), ','))")" "t"
        check "a node is written and read back" \
            "$(q "SELECT count(*) FROM pdb_cypher('CREATE (n:CheckRuntime {k: 532}) RETURN n.k AS k') r")|$(q "SELECT count(*) FROM pdb_cypher('MATCH (n:CheckRuntime) WHERE n.k = 532 RETURN n.k AS k') r")" "1|1"
        check "the default modules are installed (pdb_hybrid_search answers)" \
            "$(q "SELECT count(*) >= 0 FROM pdb_hybrid_search('check', NULL::real[], 5, NULL)")" "t"
        check "the audit log is created" "$(q "SELECT to_regclass('plexaridb.pdb_audit_log') IS NOT NULL")" "t"
        check "PDB_OPTIONAL_MODULES loaded change capture" "$(q "SELECT to_regproc('plexaridb.pdb_cdc_poll') IS NOT NULL")" "t"
        check "no upgrade check is left to run" "$(docker exec "$name" sh -c 'test -e /usr/local/bin/plexaridb-upgrade-check.sh && echo present || echo absent')" "absent"
        check "the licence and the notices are in the image" "$(docker exec "$name" sh -c 'cd /usr/share/doc/plexaridb && test -s LICENSE && test -s NOTICE && echo yes')" "yes"
        check "no Bolt server runs unasked" "$(docker exec "$name" sh -c "$bolt_answers")" "no"
    fi
    docker rm -fv "$name" >/dev/null 2>&1

    echo "=== $t: PLEXARIDB_BOLT"
    out=$(docker run --rm -e POSTGRES_PASSWORD=check -e PLEXARIDB_BOLT=yes "$img" 2>&1) && out="it started"
    check "an unknown value is refused" "$out" 'plexaridb: PLEXARIDB_BOLT is "yes"; it takes "open" or "off"'
    start_bolt() {
        docker run -d --name "$name" -e POSTGRES_PASSWORD=check -e PLEXARIDB_BOLT=open "$@" >/dev/null
        got=no
        for _ in $(seq 1 120); do
            sleep 1
            got=$(docker exec "$name" sh -c "$bolt_answers" 2>/dev/null)
            [ "$got" != yes ] || break
        done
        check "the Bolt server listens" "$got" "yes"
    }
    start_bolt -e POSTGRES_USER=checker -e POSTGRES_DB=check "$img"
    # The image's own readiness checks name the user and the database that
    # POSTGRES_USER and POSTGRES_DB give.
    # The log is read from the end of the first setup on: during it, Docker's
    # health check can reach the temporary server before POSTGRES_DB exists.
    check "the health check passes" \
        "$(docker exec "$name" sh -c "$(docker inspect -f '{{index .Config.Healthcheck.Test 1}}' "$name")" >/dev/null 2>&1 && echo yes || echo no)" "yes"
    check "the log names no missing user or database" \
        "$(docker logs "$name" 2>&1 | sed -n '/PostgreSQL init process complete/,$p' | grep -E 'FATAL: .*(role|database) ".*" does not exist' | sed 's/^.*FATAL: *//' | sort -u)" ""
    docker stop -t 30 "$name" >/dev/null
    check "a stop is clean" \
        "$(docker inspect -f '{{.State.ExitCode}}' "$name")|$(docker logs "$name" 2>&1 | tail -n 3 | grep -c 'database system is shut down' | sed 's/^[1-9][0-9]*$/shut down/')" "0|shut down"
    docker rm -fv "$name" >/dev/null 2>&1
    # A stop while the first start sets the volume up.
    docker run -d --name "$name" -e POSTGRES_PASSWORD=check -e PLEXARIDB_BOLT=open "$img" >/dev/null
    for _ in $(seq 1 300); do
        docker exec "$name" sh -c 'test -s "$PGDATA/PG_VERSION"' 2>/dev/null && break
        sleep 0.1
    done
    docker stop -t 60 "$name" >/dev/null
    docker start "$name" >/dev/null
    for _ in $(seq 1 60); do
        sleep 1
        docker exec "$name" pg_isready -h 127.0.0.1 -q 2>/dev/null && break
    done
    check "a stop during the first start leaves a whole volume" \
        "$(docker exec "$name" psql -U postgres -X -At -c "SELECT to_regproc('plexaridb.pdb_cypher') IS NOT NULL, to_regclass('plexaridb.pdb_audit_log') IS NOT NULL" 2>&1)" "t|t"
    docker rm -fv "$name" >/dev/null 2>&1
    # A superuser and a database named in files, with a space and a
    # quote; and a port of its own.  Alpine's socket directory is
    # /run/postgresql, Debian's /var/run/postgresql.
    names=$(mktemp -d); echo "app two" > "$names/user"; echo "app's graph" > "$names/db"; chmod -R a+rX "$names"
    start_bolt -v "$names:/run/names:ro" -e POSTGRES_USER_FILE=/run/names/user -e POSTGRES_DB_FILE=/run/names/db -e PDB_OPTIONAL_MODULES=cdc "$img" -c port=5433
    check "another superuser gets the extension, the audit log and the optional module" \
        "$(docker exec "$name" psql -p 5433 -U "app two" -d "app's graph" -X -At -c "SELECT to_regproc('plexaridb.pdb_cypher') IS NOT NULL, to_regclass('plexaridb.pdb_audit_log') IS NOT NULL, to_regproc('plexaridb.pdb_cdc_poll') IS NOT NULL" 2>&1)" "t|t|t"
    check "the Bolt server connects as that superuser" \
        "$(docker exec "$name" sh -c 'for p in /proc/[0-9]*; do [ "$(cat "$p/comm" 2>/dev/null)" != plexaridb-bolt ] || tr "\0" "\n" < "$p/cmdline"; done' | grep -o 'dbname=.*' | sed "s|'/run/|'/var/run/|")" "dbname='app\\'s graph' host='/var/run/postgresql' port=5433 user='app two'"
    rm -r "$names"
    docker exec "$name" sh -c 'for p in /proc/[0-9]*; do [ "$(cat "$p/comm" 2>/dev/null)" != plexaridb-bolt ] || kill -9 "${p#/proc/}"; done'
    check "the container ends with its Bolt server" "$(timeout 30 docker wait "$name")" "1"
    docker rm -fv "$name" >/dev/null 2>&1
done

if [ $fail -ne 0 ]; then
    echo "runtime-image-check: FAIL"
    exit 1
fi
echo "runtime-image-check: OK (${targets[*]})"
