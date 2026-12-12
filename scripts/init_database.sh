#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# init_database.sh -- make a database ready for PlexariDB, run inside the
# server's container (or on the server's host) as a user psql reaches as
# postgres.
#
# Usage: scripts/init_database.sh <database>
#
# Creates the database if it is missing, the plexaridb and vector
# extensions, the search_path the Bolt server and the examples expect,
# and the optional SQL modules that PDB_OPTIONAL_MODULES names
# (sql/modules/optional/, which CREATE EXTENSION does not install).  Safe
# to re-run.  docker-compose.yml runs it at start for the plexaridb
# database, and test/readme/check_readme.py for its fresh one.
#
# The loader is told "local": the container has no docker client, so a
# loader told to "docker exec" into its own container would do nothing.
# A step that fails here fails the script.
set -euo pipefail
db="${1:?usage: init_database.sh <database>}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

psql -U postgres -d postgres -v ON_ERROR_STOP=1 -tAqc \
    "SELECT 1 FROM pg_database WHERE datname = '$db'" | grep -c 1 >/dev/null \
    || createdb -U postgres "$db"
psql -U postgres -d "$db" -v ON_ERROR_STOP=1 -q <<SQL
CREATE EXTENSION IF NOT EXISTS plexaridb;
CREATE EXTENSION IF NOT EXISTS vector;
ALTER DATABASE "$db" SET search_path = plexaridb, public, pg_catalog;
SQL
# With PDB_OPTIONAL_MODULES unset or empty the loader loads nothing.
"$root/scripts/load_runtime_modules.sh" local "$db" >/dev/null
# CREATE EXTENSION creates the modules' functions; this confirms one of
# them is there, which an install script built without the modules lacks.
psql -U postgres -d "$db" -v ON_ERROR_STOP=1 -tAqc \
    "SELECT count(*) > 0 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'plexaridb' AND p.proname = 'pdb_hybrid_search'" | grep -cx t >/dev/null \
    || { echo "init_database: the extension in $db has no module functions; rebuild and reinstall it" >&2; exit 1; }
echo "init_database: $db is ready"
