#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-worker-spi-qualified.sh — background workers schema-qualify their SQL.
#
# THE BUG CLASS: code correct only under an assumed search_path. A backend
# session inherits the database's search_path; a BACKGROUND WORKER does
# not -- it connects with the default, and every unqualified pdb_*
# reference in its SPI silently breaks (a query that cannot see
# pdb_graphs, a call of pdb_graph_store_build() that finds no such
# function).  Knowing the rule does not prevent missing one call site in
# a file that qualifies every other statement, so this check reads them
# all.
#
# THE RULE: in any .c that calls BackgroundWorkerInitializeConnection,
# every SPI statement's pdb_* object reference must be written
# plexaridb.pdb_* (or plexaridb._pdb_* for an internal one). Checked by extracting the string arguments of
# SPI_execute / SPI_execute_with_args call sites and flagging bare pdb_
# names. 'pdb_logical' is allowlisted: it is an output-plugin name,
# resolved on the filesystem, not via search_path.
#
# A SECOND RULE, for the names the first cannot see.  A worker's connection
# does take the search_path the database's settings name, and the worker
# runs as the bootstrap superuser: an unqualified function, operator or
# aggregate in its SQL would be looked up in a schema the database's owner
# chose.  Every BackgroundWorkerInitializeConnection* call is therefore
# followed at once by pdb_worker_pin_search_path() (src/include/pdb_worker.h).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail=0
workers=$(grep -rl "BackgroundWorkerInitializeConnection" --include='*.c' src/ 2>/dev/null)

for f in $workers; do
    hits=$(awk '
        /SPI_execute/ { grab=1; stmt=""; ln=FNR }
        grab { stmt=stmt " " $0 }
        grab && /;[[:space:]]*$/ {
            # strip qualified references and the allowlisted plugin name,
            # then look for a surviving bare pdb_ inside the call text
            t = stmt
            gsub(/plexaridb\._?pdb_[a-z_]+/, "", t)
            gsub(/pdb_logical/, "", t)
            if (t ~ /"[^"]*pdb_[a-z_]+/ || t ~ /pdb_[a-z_]+[^"]*"/) {
                # confirm the pdb_ token sits inside a string literal
                if (t ~ /"[^"]*pdb_/)
                    print FILENAME ":" ln ": " substr(stmt, 1, 120)
            }
            grab=0
        }
    ' "$f" || true)
    if [ -n "$hits" ]; then
        echo "$hits"
        fail=1
    fi
done

unpinned=0
for f in $workers; do
    hits=$(awk '
        want && /pdb_worker_pin_search_path\(\);/ { want=0; next }
        want && !/^[[:space:]]*$/ { print FILENAME ":" ln ": the connection is not followed by pdb_worker_pin_search_path()"; want=0 }
        /BackgroundWorkerInitializeConnection(ByOid)?\(/ { want=1; ln=FNR }
    ' "$f" || true)
    if [ -n "$hits" ]; then
        echo "$hits"
        unpinned=1
    fi
done
if [ "$unpinned" -ne 0 ]; then
    echo
    echo "check-worker-spi-qualified: a background worker connects without pinning"
    echo "its search_path.  Call pdb_worker_pin_search_path() on the line after"
    echo "BackgroundWorkerInitializeConnection*: the worker is a superuser, and the"
    echo "database's own search_path setting would otherwise resolve its SQL."
    exit 1
fi

if [ "$fail" -ne 0 ]; then
    echo
    echo "check-worker-spi-qualified: a background worker's SPI references a"
    echo "pdb_* object without the plexaridb. schema. Workers do not inherit"
    echo "the database search_path; qualify the name (see header for the"
    echo "four-instance history of this class)."
else
    echo "check-worker-spi-qualified: OK (worker SPI is schema-qualified; every worker pins its search_path)"
fi
exit "$fail"
