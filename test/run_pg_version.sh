#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Build per-PG-version image and run main schedule against it.
#
# Mirrors what the GitHub Actions matrix job does so you can reproduce
# version-specific failures locally without round-tripping through CI.
#
# Usage:
#   ./test/run_pg_version.sh 14
#   ./test/run_pg_version.sh 15
#   ./test/run_pg_version.sh 16
#   ./test/run_pg_version.sh 17
#   ./test/run_pg_version.sh 18
#
# 16 is accepted and is a real cold build against a PG-16 image — NOT the
# dev container. That matters: the dev container has a warm tree and
# whatever state previous runs left, so it cannot catch a cold-build
# break the way the other four legs do. `make test-main` is the fast
# inner loop; this is the portability check.
#
# Each version gets its own ephemeral container (plexaridb-pgN-test).
# Container is removed after the run; image is kept for fast re-runs.
# ============================================================================
set -e

PG="${1:-}"
if [ -z "$PG" ]; then
    echo "Usage: $0 <pg_major_version>"
    echo "  e.g. $0 17"
    exit 2
fi

case "$PG" in
    14|15|16|17|18) ;;
    *) echo "Unsupported PG version: $PG (supported: 14, 15, 16, 17, 18)"; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOCKERFILE="$ROOT/docker/Dockerfile.pg$PG"
IMAGE="plexaridb-pg$PG"
CONTAINER="plexaridb-pg$PG-test"

if [ ! -f "$DOCKERFILE" ]; then
    echo "Missing $DOCKERFILE"
    exit 1
fi

echo "=== Building $IMAGE ==="
docker build -f "$DOCKERFILE" -t "$IMAGE" "$ROOT" >/dev/null
echo "  built"

# Clean up any previous run
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true

echo "=== Starting $CONTAINER ==="
docker run -d --name "$CONTAINER" -e POSTGRES_HOST_AUTH_METHOD=trust "$IMAGE" >/dev/null
sleep 3

# Configure shared_preload_libraries (required for WAL-apply pipeline).
docker exec "$CONTAINER" psql -U postgres -c "ALTER SYSTEM SET shared_preload_libraries = 'plexaridb'" >/dev/null
docker restart "$CONTAINER" >/dev/null

# Wait until ready
for i in $(seq 1 30); do
    docker exec "$CONTAINER" pg_isready -U postgres >/dev/null 2>&1 && break
    sleep 1
done

echo "=== Setting up contrib_regression DB ==="
docker exec "$CONTAINER" psql -U postgres -c "CREATE DATABASE contrib_regression TEMPLATE template0 LOCALE 'C.UTF-8'" >/dev/null
docker exec "$CONTAINER" psql -U postgres -d contrib_regression -c "CREATE EXTENSION plexaridb" >/dev/null
# WITH SCHEMA plexaridb, explicitly: the hardened pdb_* functions carry
# SET search_path = plexaridb, pg_catalog and resolve gen_random_bytes /
# digest ONLY there.  Without WITH SCHEMA, pgcrypto installs into the
# session's first search_path schema, which is public here (the search_path
# is set after this statement), where those functions cannot see it.
# Naming the schema keeps the result independent of statement order.
docker exec "$CONTAINER" psql -U postgres -d contrib_regression -c "CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA plexaridb" >/dev/null
docker exec "$CONTAINER" psql -U postgres -d contrib_regression \
    -c "ALTER DATABASE contrib_regression SET search_path = plexaridb, public, pg_catalog" >/dev/null

# The audit log is created on first use and belongs to the database.  The
# main schedule's tests read it without enabling auditing first.
docker exec "$CONTAINER" psql -U postgres -d contrib_regression \
    -c "SELECT plexaridb.pdb_audit_log_create()" >/dev/null
echo "  ready"

echo "=== Running main schedule on PG$PG ==="
docker exec "$CONTAINER" bash -c "
    cd /plexaridb &&
    chmod 777 /plexaridb &&
    mkdir -p /plexaridb/test/results /plexaridb/test/regression && chmod 777 /plexaridb/test/results &&
    PG_REGRESS=\$(find /usr/lib/postgresql -name pg_regress -path '*/regress/*' | head -1) &&
    \$PG_REGRESS \
        --inputdir=./test \
        --outputdir=./test \
        --bindir=\$(pg_config --bindir) \
        --host=/var/run/postgresql \
        --user=postgres \
        --dbname=contrib_regression \
        --use-existing \
        --schedule=./test/schedule/main.schedule
"
RC=$?

echo ""
if [ $RC -eq 0 ]; then
    echo "=== PG$PG: PASS ==="
    docker rm -f "$CONTAINER" >/dev/null
else
    echo "=== PG$PG: FAIL — first 80 lines of diff ==="
    docker exec "$CONTAINER" cat /plexaridb/test/regression.diffs 2>/dev/null | head -80
    echo ""
    echo "Container '$CONTAINER' kept alive for inspection."
    echo "  docker exec -it $CONTAINER bash"
    echo "  docker rm -f $CONTAINER  # when done"
fi
exit $RC
