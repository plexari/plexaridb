#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Installs every release tarball in a directory the way a user would, with
# install-remote.sh, on a system that has never held PlexariDB; then a
# restart, CREATE EXTENSION, a Cypher write and read, and the Bolt server's
# help.  Each runs on two systems, whose PostgreSQL builds differ in the
# functions they export: the official Debian image, and Rocky Linux 9 with
# the RPM packages of PostgreSQL's own repository.  release-artifacts.yml
# runs it before it publishes.
#
# Both take the newest minor release on purpose, not a pinned one: the
# tarballs are compiled against the newest, and need it.
#
# Usage: scripts/ci/release-install-test.sh DIR
#   DIR holds plexaridb-*.tar.gz and their SHA256SUMS file, for this
#   machine's architecture.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
dir=$(cd "$1" && pwd)
sums=$(basename "$(ls "$dir"/SHA256SUMS-*)")
failed=0
tested=0

# What runs inside each container, as root: $1 the PostgreSQL major version,
# $2 the tarball's name, $3 the checksum file's.
inside=$(cat <<'INSIDE'
pg=$1 package=$2 sums=$3
if command -v dnf >/dev/null; then
    repo="https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-$(uname -m)/pgdg-redhat-repo-latest.noarch.rpm"
    dnf -y -q install "$repo" >/dev/null 2>&1
    dnf -y -q module disable postgresql >/dev/null 2>&1 || true
    dnf -y -q install "postgresql$pg-server" util-linux >/dev/null 2>&1
    bin=/usr/pgsql-$pg/bin
    add_libgomp() { dnf -y -q install libgomp >/dev/null 2>&1; }
else
    bin=/usr/lib/postgresql/$pg/bin
    add_libgomp() { apt-get update -qq >/dev/null; apt-get install -y -qq libgomp1 >/dev/null 2>&1; }
fi
as_postgres() { runuser -u postgres -- "$@"; }
cd /
data=$(mktemp -d)
chown postgres "$data"
as_postgres "$bin/initdb" -D "$data" >/dev/null
server() { as_postgres "$bin/pg_ctl" -w -s -D "$data" -l "$data/server.log" "$1" || { tail -5 "$data/server.log" "$data"/log/* 2>/dev/null; exit 1; }; }
# Two libraries every server has are preloaded already, as a real server's
# may be: the installer adds to the list and keeps them.
echo "shared_preload_libraries = 'plpgsql, pgoutput'" >> "$data/postgresql.conf"
server start
install_package() { bash /install.sh --package "/packages/$package" --checksums "/packages/$sums" --configure-preload </dev/null; }

# Without libgomp, the installer must say so and change nothing.
if [[ "$(ldconfig -p)" != *libgomp.so.1* ]]; then
    if out=$(install_package); then
        echo "FAIL: installed without libgomp"; exit 1
    fi
    grep -q 'package libgomp1' <<< "$out" || { echo "$out"; echo "FAIL: libgomp is not named"; exit 1; }
    [ ! -e "$("$bin/pg_config" --pkglibdir)/plexaridb.so" ] || { echo "FAIL: a refused install left a file"; exit 1; }
    add_libgomp
fi
out=$(install_package) || { echo "$out"; exit 1; }
server restart
sql() { as_postgres "$bin/psql" -X -v ON_ERROR_STOP=1 -Atqc "$1" </dev/null; }
[ "$(sql "SHOW shared_preload_libraries")" = "plpgsql, pgoutput, plexaridb" ]
sql "CREATE EXTENSION plexaridb"
[ "$(sql "SELECT match FROM plexaridb.pdb_check_version()")" = t ]
sql "SELECT plexaridb.pdb_cypher('CREATE (:Person {name: \"Ann\"})-[:KNOWS]->(:Person {name: \"Bo\"})')" >/dev/null
answer=$(sql "SELECT plexaridb.pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) RETURN a.name + b.name AS n')")
[ "$answer" = '{"n": "AnnBo"}' ] || { echo "FAIL: the query answered $answer"; exit 1; }
/usr/local/bin/plexaridb-bolt --help >/dev/null 2>&1
echo "PASSED on PostgreSQL $(sql "SHOW server_version")"
INSIDE
)

for tarball in "$dir"/plexaridb-*.tar.gz; do
    package=$(basename "$tarball")
    pg=$(sed -n 's/.*-pg\([0-9]*\)-.*/\1/p' <<< "$package")
    for image in "postgres:$pg" rockylinux/rockylinux:9; do
        tested=$((tested + 1))
        echo "==> $package on $image"
        docker pull -q "$image" >/dev/null
        out=$(docker run --rm --shm-size 1g \
            -v "$dir:/packages:ro" -v "$root/install-remote.sh:/install.sh:ro" \
            --entrypoint bash "$image" -euo pipefail -c "$inside" inside "$pg" "$package" "$sums" 2>&1) || true
        # The last line, not the exit status, says that every step ran.
        if [[ "$(tail -1 <<< "$out")" == "PASSED on PostgreSQL $pg"* ]]; then
            tail -1 <<< "$out" | sed 's/^/    /'
        else
            tail -40 <<< "$out"
            echo "FAIL: $package on $image"
            failed=$((failed + 1))
        fi
    done
done

if [ "$tested" -eq 0 ]; then
    echo "FAIL: no tarballs in $dir"
    exit 1
fi
[ "$failed" -eq 0 ] || { echo "release-install-test: $failed of $tested installs failed"; exit 1; }
echo "release-install-test: OK ($tested installs)"
