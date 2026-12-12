#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run the default modules again over an installed extension, so an edit to
# a file under sql/modules/ takes effect without a rebuild.  `make
# reload-sql` calls this.  The container and database come from
# scripts/pdb-env.sh and PDB_DB.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/scripts/pdb-env.sh"
PDB_RELOAD_DEFAULT_MODULES=1 exec "$ROOT/scripts/load_runtime_modules.sh" \
    "$PDB_CONTAINER" "${PDB_DB:-postgres}"
