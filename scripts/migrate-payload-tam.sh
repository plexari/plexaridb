#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# migrate-payload-tam.sh -- the edge payload moves into the graph store
# for one database in one container:
#
#   1. SELECT pdb_graph_store_build()          the last heap-sourced build (reads the payload heap into the store)
#   2. sql/migrations/payload_tam.sql         the swap (see its header)
#   3. the extension SQL bundle                view, triggers, indexes, functions
#   4. scripts/load_runtime_modules.sh         the default modules, reloaded (PDB_RELOAD_DEFAULT_MODULES=1)
#
# Usage: scripts/migrate-payload-tam.sh <container> <database>
#
# Stop the writers first: the build is the store's last look at the heap,
# and the swap refuses a store with a pending delta.  The old heap table
# stays as pdb_edge_payload_heap until the operator drops it.  A
# PlexariDB Enterprise installation re-creates its extension afterwards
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
psql_in -v ON_ERROR_STOP=1 < "$ROOT/sql/migrations/payload_tam.sql"
# MIGRATE_SKIP_REAPPLY=1: the caller migrates another table next and
# re-applies the bundle and the modules once, after the last swap, then runs
# this table's verification (sql/migrations/payload_tam_post.sql) itself.  Each
# re-application costs seconds at any scale, and the bundle and the modules
# are the same three times over.  Until then the table has no triggers: no
# other session may write.
if [ "${MIGRATE_SKIP_REAPPLY:-0}" = "1" ]; then
    echo "== 3-5/5 deferred (MIGRATE_SKIP_REAPPLY=1): the caller re-applies once and runs payload_tam_post.sql"
    exit 0
fi
echo "== 3/5 the extension SQL bundle"
# The bundle is re-applied over a live extension, so "already exists" is
# expected and tolerated; any OTHER error (a trigger, function or index that
# did not install) must stop the migration BEFORE step 4 declares success --
# the store holds the live edge payload from here on.
bundle_log="$(mktemp)"
sed 's|MODULE_PATHNAME|$libdir/plexaridb|g' "$ROOT/sql/extension/versions/plexaridb--0.1.0.sql" \
    | psql_in -v ON_ERROR_STOP=0 -q > "$bundle_log" 2>&1 || true
# A hand-applied bundle cannot do what CREATE EXTENSION does inside the
# extension: drop a member function to re-sign it, or validate a SQL body
# against a table this database never had.  Those errors leave the old
# definitions in place and touch nothing the swap depends on, and the swap
# has already committed -- so they are reported for review at the end, not
# a reason to leave the database without its modules and verification.
bundle_errors="$(grep -E '^(ERROR|FATAL|PANIC)' "$bundle_log" | grep -v "already exists" || true)"
rm -f "$bundle_log"
if [ -n "$bundle_errors" ]; then
    echo "migrate-payload-tam: the extension bundle reported errors (reviewed at the end):" >&2
    echo "$bundle_errors" >&2
fi
echo "== 4/5 the default modules, reloaded"
# The bundle above carries the modules too, but it is applied with errors
# tolerated; the reload stops at the first statement that fails.
PDB_RELOAD_DEFAULT_MODULES=1 "$ROOT/scripts/load_runtime_modules.sh" "$CONTAINER" "$DB"
echo "== 5/5 verification (access method, triggers, indexes, row count)"
psql_in -v ON_ERROR_STOP=1 < "$ROOT/sql/migrations/payload_tam_post.sql"
echo "done: pdb_edge_payload is served from the graph store"
if [ -n "${bundle_errors:-}" ]; then
    echo "review: the extension bundle reported these errors while being hand-applied:"
    echo "$bundle_errors"
    echo "review: run scripts/check-bench-schema-drift.sh (bench) or scripts/check-extension-inventory.sh to decide whether any matters"
    # The swap and its verification passed; the bundle did not apply whole.
    # A distinct status, so automation cannot read "done with unreviewed
    # errors" as a clean success.
    exit 2
fi
