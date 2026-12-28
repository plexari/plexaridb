#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# Load SQL module files (sql/modules/) into a database with psql.
#
# The default modules (sql/modules/{core,utilities,extensions,advanced})
# are part of the extension: tools/build_extension_sql.sh appends them to
# the install script, so CREATE EXTENSION plexaridb creates everything in
# them and ALTER EXTENSION plexaridb UPDATE updates it.  This script is
# for the two cases that script does not cover:
#
#   - the optional modules (sql/modules/optional/), which are not part of
#     the extension.  PDB_OPTIONAL_MODULES names their files without .sql,
#     space-separated, or is "all".  An unknown name fails the load.
#     PDB_OPTIONAL_MODULES=cdc turns on change capture: the change log the
#     consumer functions and the feed read, which every graph write pays
#     for.  The regress template and the isolation database load all of
#     them, so what ships opt-in is still tested.
#   - a contributor's reload of changed module SQL into a development
#     database, without a rebuild: PDB_RELOAD_DEFAULT_MODULES=1 runs the
#     default modules again over the installed ones.  CREATE OR REPLACE
#     keeps a function a member of the extension; a function the reload
#     creates for the first time is not a member until the database is
#     created again from the rebuilt script.
#
# With neither variable set the script loads nothing.
#
# The files are written for the CREATE EXTENSION pipeline, where
# PostgreSQL substitutes MODULE_PATHNAME from the control file; this
# script makes the same substitution.  The load stops at the first
# statement that fails, prints the file and the error, and exits 1.
# Every file loads into a database that has none of the companion
# extensions (pgvector, pg_trgm, pgcrypto, fuzzystrmatch), and loads
# again over itself.
#
# Usage:
#   scripts/load_runtime_modules.sh <container> <database> [modules_dir]
#
#   container    docker container name (e.g. "$PDB_CONTAINER"); use "local"
#                to run psql directly on the host
#   database     target database (e.g. plexaridb, contrib_regression)
#   modules_dir  path to sql/modules as seen FROM THE CALLER (default:
#                <repo>/sql/modules relative to this script)
set +e

CONTAINER="${1:?usage: load_runtime_modules.sh <container> <database> [modules_dir]}"
DB="${2:?usage: load_runtime_modules.sh <container> <database> [modules_dir]}"
# The module files are loaded in code-point order whatever the caller's
# locale, the order tools/build_extension_sql.sh gives the install script:
# a shell pattern sorts its matches by the locale's collation, and locales
# disagree about a name that goes on with an underscore where another ends.
export LC_ALL=C
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODULES_DIR="${3:-$ROOT/sql/modules}"

# The modules name their objects unqualified; the extension schema must
# lead the search_path or a server without that default (the dev
# container) files them under public, where the extension's own functions
# never find them.  PGOPTIONS carries it into every psql below.
PDB_PGOPTIONS="-csearch_path=plexaridb,pg_catalog,public"
run_psql() {
    if [ "$CONTAINER" = "local" ]; then
        PGOPTIONS="$PDB_PGOPTIONS" psql -U "${PDB_PGUSER:-postgres}" -d "$DB" -v ON_ERROR_STOP=1 -q -f -
    else
        docker exec -i -e PGOPTIONS="$PDB_PGOPTIONS" "$CONTAINER" psql -U postgres -d "$DB" \
            -v ON_ERROR_STOP=1 -q -f -
    fi
}

# Core-table indexes come from sql/indexes.toml, the one list that decides
# them.  The module files
# carry a marker rather than CREATE INDEX statements; expand it here the
# same way tools/build_extension_sql.sh does for the extension bundle.  A
# module load that skipped this would leave the marker as a comment and
# create no indexes at all.
GEN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/sql/generated"
if [ ! -f "$GEN_DIR/indexes.sql" ]; then
    bash "$GEN_DIR/../tools/build_index_sql.sh" >/dev/null 2>&1 || true
fi

expand_indexes() {
    if grep -qE '@@PDB_GENERATED_(BULK_LOAD_)?(INDEXES|LIMITS)(:[a-z_]+)?@@' "$1"; then
        awk -v gen="$GEN_DIR" '
            function splice(file,   line) {
                while ((getline line < file) > 0)
                    if (line !~ /^-- (Copyright|This file|the Apache|SPDX|Auto-generated|DO NOT EDIT|the manifest|Add or remove|secondary|excluded|so is)/ && line != "--")
                        print line
                close(file)
            }
            /@@PDB_GENERATED_INDEXES:[a-z_]+@@/ {
                t = $0; sub(/.*@@PDB_GENERATED_INDEXES:/, "", t); sub(/@@.*/, "", t)
                splice(gen "/indexes_" t ".sql"); next
            }
            /@@PDB_GENERATED_LIMITS@@/            { splice(gen "/limits.sql"); next }
            /@@PDB_GENERATED_INDEXES@@/ { splice(gen "/indexes.sql"); next }
            { print }' "$1"
    else
        cat "$1"
    fi
}

# Load one file.  psql's notices and its error arrive on standard error;
# they are shown only when the file fails.
load_file() {
    local messages
    # A failed expansion must fail the load, not hand psql half a file.
    set -o pipefail
    if ! messages="$(expand_indexes "$1" | sed 's|MODULE_PATHNAME|$libdir/plexaridb|g' | run_psql 2>&1 >/dev/null)"; then
        echo "load_runtime_modules: ${1#"$MODULES_DIR"/} failed in $DB:" >&2
        printf '%s\n' "$messages" | grep -v -E '^psql:<stdin>:[0-9]+: NOTICE:' >&2
        exit 1
    fi
    loaded=$((loaded + 1))
}

loaded=0
# Every module belongs in the extension's schema.  Without the extension
# the names would resolve to another schema, so say what is missing.
if ! echo "SELECT 'extension_is_installed' FROM pg_extension WHERE extname = 'plexaridb'" | run_psql | grep -c extension_is_installed >/dev/null; then
    echo "load_runtime_modules: database $DB has no plexaridb extension; run CREATE EXTENSION plexaridb there first" >&2
    exit 1
fi
if [ "${PDB_RELOAD_DEFAULT_MODULES:-0}" = "1" ]; then
    for subdir in core utilities extensions advanced; do
        for f in "$MODULES_DIR/$subdir"/*.sql; do
            [ -f "$f" ] || continue
            load_file "$f"
        done
    done
fi

optional="${PDB_OPTIONAL_MODULES:-}"
if [ "$optional" = "all" ]; then
    optional="$(ls "$MODULES_DIR/optional"/*.sql 2>/dev/null | xargs -r -n1 basename | sed 's/\.sql$//' | tr '\n' ' ')"
fi
for name in $optional; do
    # A module is named by its file's name, never by a path.
    case "$name" in
        *[!a-z0-9_]*|"")
            echo "load_runtime_modules: \"$name\" is not a module name (letters, digits and _ only)" >&2
            exit 1 ;;
    esac
    f="$MODULES_DIR/optional/$name.sql"
    if [ ! -f "$f" ]; then
        echo "load_runtime_modules: no optional module $name (sql/modules/optional/$name.sql)" >&2
        exit 1
    fi
    load_file "$f"
done

echo "load_runtime_modules: loaded $loaded module files into $DB"
