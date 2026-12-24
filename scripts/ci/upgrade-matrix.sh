#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Major-version upgrade matrix -- local.
#
# Builds docker/Dockerfile.upgrade (PostgreSQL 15-18 side by side, PlexariDB
# built for each), then runs test/tap/t/046_pg_upgrade_store.pl for every
# step up between supported versions: an old cluster holding a graph,
# upgraded by scripts/pg_upgrade_plexaridb.sh in copy and link mode.  The
# test and the script come from this checkout (mounted); the extension is
# the image's build of it, so rebuild after a C change (the script does).
# The gate runs the same test same-version; this runs it across versions.
#
# Usage:
#   bash scripts/ci/upgrade-matrix.sh            # 15->16 16->17 17->18
#   bash scripts/ci/upgrade-matrix.sh 16:17      # one path
#
# Exits non-zero if any path fails.
set -u

# One long run at a time on this host (scripts/with-host-lock.sh).
if [ -z "${PDB_HOST_LOCK_HELD:-}" ]; then
    exec bash "$(dirname "$0")/../with-host-lock.sh" bash "$0" "$@"
fi

cd "$(dirname "$0")/../.."

PATHS="${*:-15:16 16:17 17:18}"
IMAGE="plexaridb-upgrade:test"
LOG_DIR="${TMPDIR:-/tmp}/plexaridb-upgrade-matrix"
mkdir -p "$LOG_DIR"

echo "[1/2] Building $IMAGE ..."
if ! docker build -q -f docker/Dockerfile.upgrade -t "$IMAGE" . > "$LOG_DIR/build.log" 2>&1; then
    echo "FAIL -- image build error"
    tail -20 "$LOG_DIR/build.log" | sed 's/^/  /'
    exit 1
fi

fail=0
declare -A RESULT
echo "[2/2] Upgrade paths: $PATHS"
for p in $PATHS; do
    old=${p%%:*} new=${p##*:}
    log="$LOG_DIR/upgrade-$old-$new.log"
    docker run --rm -v "$PWD:/plexaridb:ro" --entrypoint bash "$IMAGE" -c "
        set -e
        mkdir -p /tmp/tap/data /tmp/tap/log && chown -R postgres /tmp/tap
        su postgres -c 'cd /plexaridb && \
            PATH=/usr/lib/postgresql/$new/bin:\$PATH \
            PG_REGRESS=/usr/lib/postgresql/$new/lib/pgxs/src/test/regress/pg_regress \
            TESTDATADIR=/tmp/tap/data TESTLOGDIR=/tmp/tap/log \
            PDB_UPGRADE_OLD=/usr/lib/postgresql/$old PDB_UPGRADE_NEW=/usr/lib/postgresql/$new \
            prove -v -I /usr/lib/postgresql/$new/lib/pgxs/src/test/perl test/tap/t/046_pg_upgrade_store.pl' \
        || { tail -60 /tmp/tap/log/regress_log_046_pg_upgrade_store 2>/dev/null; exit 1; }
    " > "$log" 2>&1
    if [ $? -eq 0 ]; then
        RESULT[$p]=pass
    else
        RESULT[$p]=fail; fail=1
    fi
    printf '  %-8s %s  (%s)\n' "$old->$new" "${RESULT[$p]}" "$log"
    [ "${RESULT[$p]}" = fail ] && grep -E "^not ok|got:|expected:" "$log" | head -10 | sed 's/^/    /'
done
exit $fail
