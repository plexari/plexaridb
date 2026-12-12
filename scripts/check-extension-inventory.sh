#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-extension-inventory.sh — a fresh CREATE EXTENSION defines exactly the
# functions sql/generated/extension_functions.txt records.
#
# WHY THIS EXISTS
#
# tools/build_extension_sql.sh builds
# sql/extension/versions/plexaridb--0.1.0.sql by concatenating
# sql/extension/*.sql in the lexical order of their names (the Makefile
# rule runs it).  Two consequences:
#
#   1. Renaming a numbered file is safe only while the number is unchanged.
#      Renumbering reorders the install, so a function that depends on an
#      earlier file's output can fail to be created, or a later
#      CREATE OR REPLACE can win over the definition meant to stand.
#   2. Splitting a file introduces new numbers and does the same thing.
#
# Neither shows up as a failing test unless some test happens to call the
# lost function, and with well over a thousand functions and partial call
# coverage that cannot be assumed, so the inventory is compared directly.
#
# A rename that keeps the numeric prefix keeps the install order; this
# check verifies that, and catches a rename that does not.
#
# The check reads the build installed in the dev container (it runs
# CREATE EXTENSION there) and is skipped when the container is not
# running.
#
# sql/generated/function_arguments.txt holds the same functions with their
# full argument lists, defaults included (pg_get_function_arguments), and is
# checked the same way: tools/public_surface.py reads it to tell whether a
# function changed since the last release still accepts every call the
# released one did.
#
# To regenerate after an INTENTIONAL change:
#   bash scripts/check-extension-inventory.sh --regenerate
# Read the diff first.  A shrinking inventory is a lost function.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

. "$ROOT/scripts/pdb-env.sh"
CONTAINER="$PDB_CONTAINER"
MANIFEST="sql/generated/extension_functions.txt"
ARGS_MANIFEST="sql/generated/function_arguments.txt"
DB="pdb_inv_check_$$"
REGEN=0
[ "${1:-}" = "--regenerate" ] && REGEN=1

if ! docker ps --format '{{.Names}}' | grep -cx "$CONTAINER" >/dev/null; then
    echo "check-extension-inventory: container '$CONTAINER' not running -- SKIPPED"
    exit 0
fi

# The scratch database and the temporary files go however the script ends:
# a normal exit, an error, or an interrupt or kill (each signal exits, which
# runs the EXIT trap).
WORK="$(mktemp -d)"
ACTUAL="$WORK/actual"
ACTUAL_ARGS="$WORK/actual_args"
DIFF="$WORK/diff"
cleanup() {
    docker exec "$CONTAINER" psql -U postgres -c "DROP DATABASE IF EXISTS $DB;" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

docker exec "$CONTAINER" psql -U postgres -c "CREATE DATABASE $DB;" >/dev/null
if ! docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "CREATE EXTENSION plexaridb;" >/dev/null 2>&1; then
    echo "check-extension-inventory: CREATE EXTENSION FAILED from the installed bundle."
    docker exec "$CONTAINER" psql -U postgres -d "$DB" -c "CREATE EXTENSION plexaridb;" 2>&1 | tail -5
    exit 1
fi

# scripts/ci/verify-instruments.sh reads this file's names back from the
# serving database; it must qualify them the same way.
docker exec "$CONTAINER" psql -U postgres -d "$DB" -Atc \
    "SELECT CASE WHEN n.nspname = 'plexaridb' THEN '' ELSE n.nspname||'.' END
            ||p.proname||'('||pg_get_function_identity_arguments(p.oid)||')'
     FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'plexaridb'
        OR n.oid IN (SELECT d.objid FROM pg_depend d
                      WHERE d.classid = 'pg_namespace'::regclass AND d.deptype = 'e'
                        AND d.refobjid = (SELECT oid FROM pg_extension
                                           WHERE extname = 'plexaridb'))
     ORDER BY 1;" > "$ACTUAL"
docker exec "$CONTAINER" psql -U postgres -d "$DB" -Atc \
    "SELECT CASE WHEN n.nspname = 'plexaridb' THEN '' ELSE n.nspname||'.' END
            ||p.proname||'('||pg_get_function_arguments(p.oid)||')'
     FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'plexaridb'
        OR n.oid IN (SELECT d.objid FROM pg_depend d
                      WHERE d.classid = 'pg_namespace'::regclass AND d.deptype = 'e'
                        AND d.refobjid = (SELECT oid FROM pg_extension
                                           WHERE extname = 'plexaridb'))
     ORDER BY 1;" > "$ACTUAL_ARGS"

if [ "$REGEN" = "1" ]; then
    cp "$ACTUAL" "$MANIFEST"
    cp "$ACTUAL_ARGS" "$ARGS_MANIFEST"
    echo "check-extension-inventory: regenerated $MANIFEST and $ARGS_MANIFEST ($(wc -l < "$MANIFEST") functions)"
    exit 0
fi

if [ ! -f "$ARGS_MANIFEST" ] || ! diff -q "$ARGS_MANIFEST" "$ACTUAL_ARGS" >/dev/null 2>&1; then
    echo "check-extension-inventory: FAILED -- $ARGS_MANIFEST is not the installed build's"
    echo "argument lists; review the change, then:"
    echo "  bash scripts/check-extension-inventory.sh --regenerate"
    diff -u "$ARGS_MANIFEST" "$ACTUAL_ARGS" 2>&1 | sed -n '1,20p' || true
    exit 1
fi

if [ ! -f "$MANIFEST" ]; then
    echo "check-extension-inventory: $MANIFEST missing -- run with --regenerate"
    exit 1
fi

if diff -u "$MANIFEST" "$ACTUAL" > "$DIFF" 2>&1; then
    echo "check-extension-inventory: OK ($(wc -l < "$MANIFEST") functions)"
    exit 0
fi

LOST=$(grep -c '^-[^-]' "$DIFF" || true)
GAINED=$(grep -c '^+[^+]' "$DIFF" || true)
echo "check-extension-inventory: FAILED -- extension function inventory changed."
echo "  lost:   $LOST"
echo "  gained: $GAINED"
echo ""
head -40 "$DIFF"
echo ""
if [ "$LOST" -gt 0 ]; then
    echo "A LOST function is the dangerous direction: the install order in"
    echo "sql/extension/versions/plexaridb--0.1.0.sql is a lexical sort over the"
    echo "numbered files, so a rename or split that changes a number can drop a"
    echo "definition without any test failing."
fi
echo "If this change is intentional, review the diff, then:"
echo "  bash scripts/check-extension-inventory.sh --regenerate"
exit 1
