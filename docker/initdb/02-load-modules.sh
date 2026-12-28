#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# First init of an image's volume, after 01-plexaridb.sql has created the
# extension (and with it every default module) in the database the image
# creates.  Two things are left for this script:
#
#   - the audit log.  It is created on first use and belongs to the
#     database, not to the extension; creating it here means it is there
#     before auditing is enabled, and before the enterprise extension, which
#     attaches its hash chain to the audit log it finds when it is created.
#   - the optional modules (sql/modules/optional), which are not part of the
#     extension.  The loader reads PDB_OPTIONAL_MODULES from the container's
#     environment: `docker run -e PDB_OPTIONAL_MODULES=cdc` adds change
#     capture.  With the variable unset nothing is loaded.
set -e
# The PostgreSQL image's entrypoint names the superuser and the database: the
# database is called after the user when only the user was chosen.
user="${POSTGRES_USER:-postgres}"
db="${POSTGRES_DB:-$user}"
psql -U "$user" -d "$db" -v ON_ERROR_STOP=1 -q \
    -c "SELECT plexaridb.pdb_audit_log_create();" >/dev/null
if [ -n "${PDB_OPTIONAL_MODULES:-}" ]; then
    export PDB_PGUSER="$user"
    /opt/plexaridb/scripts/load_runtime_modules.sh local "$db" /opt/plexaridb/sql/modules
fi
