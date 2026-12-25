#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-pgvector-settings.sh -- the extension asks pgvector for its
# settings; it does not read them raw or remember their defaults.
#
# THE CLASS
#
# pgvector defines its settings (hnsw.ef_search, ivfflat.probes and the
# rest) when its library is loaded, which a session does the first time
# it touches the vector type.  Before that, current_setting() on one of
# them answers NULL.  Code that reads the setting raw therefore needs
# something to say in a new session, and what it said was a number
# written down from the pgvector release of the day: the default, or the
# highest value accepted.  pgvector changes both between releases, so
# the function then reports a value that is not in force, or refuses or
# accepts a value pgvector would not.
#
# THE RULE
#
# In the extension's SQL (sql/extension, sql/modules) nothing reads a
# pgvector setting with current_setting() or SHOW.  The one reader is
# pdb_pgvector_setting(), which loads the library first and returns
# pgvector's own row from pg_settings: the value, the starting value and
# the range.  A function that needs any of them calls it.
#
# _pdb_ann_reach() is the exception.  Every search calls it, and reading
# pg_settings there costs more than the search.  It may read the values raw
# after its own read of the vector type, which loads the library; it names
# no default, and leaves out a setting that answers NULL.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

rc=0
n=0
raw="current_setting[[:space:]]*\([[:space:]]*'(hnsw|ivfflat)\.|^[^-]*SHOW[[:space:]]+(hnsw|ivfflat)\."
while IFS= read -r f; do
    n=$((n + 1))
    # _pdb_ann_reach's body after its read of the vector type, blanked.
    hits=$(awk '
        /^CREATE OR REPLACE FUNCTION _pdb_ann_reach\(/ { reach = 1 }
        /^\$\$ LANGUAGE/ { reach = 0; loaded = 0 }
        { print (reach && loaded) ? "" : $0 }
        reach && /EXECUTE format\(.SELECT ..\[0\]..::%I\.vector., vschema\);/ { loaded = 1 }
        ' "$f" | grep -nEi "$raw" || true)
    [ -n "$hits" ] || continue
    while IFS=: read -r line _; do
        echo "check-pgvector-settings: $f:$line reads a pgvector setting raw, which answers NULL until the session has loaded pgvector: call pdb_pgvector_setting()"
        rc=1
    done <<< "$hits"
done < <(ls sql/extension/[0-9]*.sql; find sql/modules -name '*.sql' 2>/dev/null | sort)

if ! grep -q "^CREATE OR REPLACE FUNCTION pdb_pgvector_setting(" sql/extension/006_vector_utilities.sql; then
    echo "check-pgvector-settings: sql/extension/006_vector_utilities.sql does not define pdb_pgvector_setting(), the one reader of pgvector's settings"
    rc=1
fi
[ $rc -eq 0 ] && echo "check-pgvector-settings: ok ($n SQL files, none reads a pgvector setting raw)"
exit $rc
