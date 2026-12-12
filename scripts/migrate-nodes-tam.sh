#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# migrate-nodes-tam.sh -- pdb_nodes moves into the graph store for one
# database in one container:
#
#   1. SELECT pdb_graph_store_build()          the last heap-sourced build (reads the node heap into the store)
#   2. sql/migrations/nodes_tam.sql           the swap (see its header)
#   3. the extension SQL bundle                triggers, views, policies, indexes, functions
#   4. scripts/load_runtime_modules.sh         the default modules, reloaded (PDB_RELOAD_DEFAULT_MODULES=1)
#   5. sql/migrations/nodes_tam_post.sql      verification
#
# Usage: scripts/migrate-nodes-tam.sh <container> <database>
#
# Stop the writers first: the build is the store's last look at the heap,
# and the swap refuses a store with a pending delta.  The old heap table
# stays as pdb_nodes_heap until the operator drops it.  A PlexariDB
# Enterprise installation re-creates its extension afterwards
# (DROP EXTENSION plexaridb_enterprise; CREATE EXTENSION plexaridb_enterprise).
set -euo pipefail
CONTAINER="${1:?container}"
DB="${2:?database}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

psql_in() {
    docker exec -i -e PGOPTIONS='-c search_path=plexaridb,public,pg_catalog' \
        "$CONTAINER" psql -U postgres -d "$DB" "$@"
}

# A rerun after a failed swap must not repeat the full-store build: the swap
# refuses unless the store is fresh, so skipping the build is safe when a
# fresh one exists.
if [ "${MIGRATE_SKIP_BUILD:-0}" = "1" ]; then
    echo "== 1/5 the last heap-sourced build: skipped (MIGRATE_SKIP_BUILD=1; the swap verifies freshness)"
else
    echo "== 1/5 the last heap-sourced build"
    psql_in -v ON_ERROR_STOP=1 -c "SELECT pdb_graph_store_build();"
fi
echo "== 2/5 the swap"
psql_in -v ON_ERROR_STOP=1 < "$ROOT/sql/migrations/nodes_tam.sql"
echo "== 3/5 the extension SQL bundle"
# The bundle is re-applied over a live extension, so "already exists" is
# expected and tolerated; any OTHER error is reported at the end (see
# migrate-payload-tam.sh for why it does not stop the migration here).
bundle_log="$(mktemp)"
sed 's|MODULE_PATHNAME|$libdir/plexaridb|g' "$ROOT/sql/extension/versions/plexaridb--0.1.0.sql" \
    | psql_in -v ON_ERROR_STOP=0 -q > "$bundle_log" 2>&1 || true
bundle_errors="$(grep -E '^(ERROR|FATAL|PANIC)' "$bundle_log" | grep -v "already exists" || true)"
rm -f "$bundle_log"
if [ -n "$bundle_errors" ]; then
    echo "migrate-nodes-tam: the extension bundle reported errors (reviewed at the end):" >&2
    echo "$bundle_errors" >&2
fi
echo "== 4/5 the default modules, reloaded"
# The bundle above carries the modules too, but it is applied with errors
# tolerated; the reload stops at the first statement that fails.
PDB_RELOAD_DEFAULT_MODULES=1 "$ROOT/scripts/load_runtime_modules.sh" "$CONTAINER" "$DB"
echo "== 5/5 verification (access method, triggers, dependencies, sampled rows)"
psql_in -v ON_ERROR_STOP=1 < "$ROOT/sql/migrations/nodes_tam_post.sql"
echo "done: pdb_nodes is served from the graph store"
if [ -n "${bundle_errors:-}" ]; then
    echo "review: the extension bundle reported these errors while being hand-applied:"
    echo "$bundle_errors"
    echo "review: run scripts/check-bench-schema-drift.sh (bench) or scripts/check-extension-inventory.sh to decide whether any matters"
    # The swap and its verification passed; the bundle did not apply whole.
    exit 2
fi
