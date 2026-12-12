#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Set up a PlexariDB database in the dev container: the extension, its
# optional companions, the search_path and the audit log.
# Usage: ./scripts/setup_db.sh [database_name]
set -e

DB="${1:-plexaridb}"
. "$(dirname "$0")/pdb-env.sh"
CONTAINER="$PDB_CONTAINER"

echo "Setting up PlexariDB in database: $DB"

# Wait for PostgreSQL to accept connections.
for i in $(seq 1 30); do
    docker exec "$CONTAINER" pg_isready -p 5432 2>/dev/null && break
    sleep 2
done

# Create DB if needed
docker exec "$CONTAINER" psql -U postgres -c "CREATE DATABASE $DB" 2>/dev/null || true

# Create extensions
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "CREATE EXTENSION IF NOT EXISTS plexaridb" 2>/dev/null
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "CREATE EXTENSION IF NOT EXISTS pgcrypto" 2>/dev/null
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "CREATE EXTENSION IF NOT EXISTS pg_trgm" 2>/dev/null

# Extension objects live in the plexaridb schema; make them reachable from
# unqualified queries (pdb_edges, pdb_nodes, …).
docker exec "$CONTAINER" psql -U postgres -c "ALTER DATABASE \"$DB\" SET search_path = plexaridb, public" 2>/dev/null

# Create undirected view (qualify with schema since ALTER DATABASE only
# affects NEW sessions, not this one).
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "
SET search_path = plexaridb, public;
CREATE OR REPLACE VIEW pdb_edges_undirected WITH (security_invoker = true) AS
SELECT edge_id, from_node, to_node, edge_type, properties, weight, graph_id, created_at FROM pdb_edges
UNION ALL
SELECT edge_id, to_node AS from_node, from_node AS to_node, edge_type, properties, weight, graph_id, created_at FROM pdb_edges;
" 2>/dev/null

# CREATE EXTENSION created the modules' functions and tables.  The audit
# log is created on first use and belongs to the database; it is created
# here so that a development database has it before auditing is enabled.
docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "SELECT plexaridb.pdb_audit_log_create()" >/dev/null 2>&1

count=$(docker exec "$CONTAINER" psql -U postgres -d "$DB" -t -A -c "SELECT COUNT(*) FROM pg_proc WHERE proname LIKE 'pdb_%' OR proname LIKE 'apoc_%'" 2>/dev/null)
echo "Done: $count functions installed"
