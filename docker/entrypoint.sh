#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# Entrypoint of the production images.  It runs the PostgreSQL image's own
# entrypoint and, only when PLEXARIDB_BOLT asks for it, the Bolt server
# beside it:
#
#   PLEXARIDB_BOLT unset, empty or "off"   PostgreSQL alone.
#   PLEXARIDB_BOLT=open                    PostgreSQL and a Bolt server that
#     accepts any credentials and runs every client as the superuser
#     POSTGRES_USER names, postgres by default.  This is for trying PlexariDB out with its port published
#     on 127.0.0.1, never for real data.
#
# A Bolt server that checks credentials runs in a container of its own, as
# the manifests in deploy/ do.
#
# With the Bolt server on, this script stays the container's first process
# instead of handing over to PostgreSQL: PostgreSQL would take a crash of a
# child it did not start for a crash of one of its own processes, and
# restart them all.
set -euo pipefail

case "${PLEXARIDB_BOLT:-off}" in
    off) exec docker-entrypoint.sh "$@" ;;
    open) ;;
    *)
        echo "plexaridb: PLEXARIDB_BOLT is \"$PLEXARIDB_BOLT\"; it takes \"open\" or \"off\"" >&2
        exit 1 ;;
esac
# A command other than the server, such as a shell, runs by itself.
case "${1:-}" in
    postgres|-*) ;;
    *) exec docker-entrypoint.sh "$@" ;;
esac

# A variable of the PostgreSQL image, given as NAME or as a file that
# NAME_FILE names.
setting() {
    local file="$1_FILE"
    if [ -n "${!file:-}" ]; then cat "${!file}"; else echo "${!1:-$2}"; fi
}

# A value in a connection string: quoted, so that a name may hold a space.
quoted() {
    local value=${1//\\/\\\\}
    printf "'%s'" "${value//\'/\\\'}"
}

# Read before anything starts: a file that cannot be read ends the container.
user=$(setting POSTGRES_USER postgres)
db=$(setting POSTGRES_DB "$user")

# In a session of its own, so that Ctrl-C in a terminal reaches this script
# only, and not the setup's programs or PostgreSQL.
setsid docker-entrypoint.sh "$@" &
server=$!
bolt=
stopping=

running() { kill -0 "$1" 2>/dev/null; }

# The PostgreSQL image's entrypoint is a shell script that becomes PostgreSQL
# once the volume is set up.
setting_up() { running "$server" && [ "$(cat "/proc/$server/comm" 2>/dev/null)" != postgres ]; }

# SIGINT asks PostgreSQL for a fast shutdown.  A stop that comes while the
# volume is being set up waits for that to end: cut short, it would leave a
# volume that the next start takes for a finished one.  Docker kills the
# container when its stop timeout, 10 seconds by default, runs out first.
stop_server() {
    stopping=1
    setting_up || kill -INT "$server" 2>/dev/null || true
}
trap stop_server INT TERM

# Whether the server takes connections, at the port and the socket directory
# it wrote to postmaster.pid (lines 4 and 5), which its arguments or its
# configuration can choose.  The file is in the data directory, which can be
# chosen too and is where the server runs; only the server's own user may
# look that up.  Setup has ended by then: the temporary server of the first
# start would answer too.
as_postgres=()
[ "$(id -u)" != 0 ] || as_postgres=(gosu postgres)
port= host=
ready() {
    ! setting_up || return 1
    { read -r _; read -r _; read -r _; read -r port; read -r host; } \
        < <("${as_postgres[@]}" cat "/proc/$server/cwd/postmaster.pid" 2>/dev/null) || return 1
    host=${host:-127.0.0.1}
    # Without -U and -d, pg_isready asks as the user running this script, by
    # default root, and the server logs that no such role exists.
    pg_isready -h "$host" -p "$port" -U "$user" -d "dbname=$(quoted "$db")" -q
}

until ready || ! running "$server"; do
    sleep 0.5 || true   # Ctrl-C in a terminal ends the sleep too
    [ -z "$stopping" ] || stop_server
done

if running "$server" && [ -z "$stopping" ]; then
    "${as_postgres[@]}" /usr/local/bin/plexaridb-bolt --port 7687 \
        --metrics-port 8080 --metrics-bind-address 0.0.0.0 \
        --pg-connstr "dbname=$(quoted "$db") host=$(quoted "$host") port=$port user=$(quoted "$user")" \
        --insecure-open-access &
    bolt=$!
    # A signal ends the wait early, so what ended it is looked at each time.
    while running "$server" && running "$bolt"; do
        wait -n "$server" "$bolt" || true
    done
fi

# A container whose Bolt server has died must not look healthy.
bolt_died=
[ -z "$stopping" ] || stop_server
if [ -n "$bolt" ] && [ -z "$stopping" ] && running "$server"; then
    echo "plexaridb: the Bolt server stopped; stopping PostgreSQL" >&2
    bolt_died=1
    stop_server
fi
while running "$server"; do
    wait "$server" || true
done
status=0
wait "$server" || status=$?
[ -z "$bolt_died" ] || status=1
exit "$status"
