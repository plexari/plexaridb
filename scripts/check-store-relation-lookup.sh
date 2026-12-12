#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-store-relation-lookup.sh — the engine opens its own relations by
# name only in the extension's schema (pdb_relid()).
#
# THE CLASS
#
# A relation the engine opens by name from C must be the extension's own.
# A lookup such as get_relname_relid(name, InvalidOid), then `public`,
# then `plexaridb` never matches in namespace 0, so `public` comes first:
# an empty table planted as public.pdb_nodes (the database owner can
# create one on PostgreSQL 15 and later, every user on 14) is read as the
# node set, and one store build empties the node table for good (pdb_nodes
# keeps its rows in the store).  pdb_relid() resolves in the schema
# pg_extension records for the extension, and nowhere else.
#
# The same holds for a schema a session names: a setting that names the
# schema, settable by any role, would let a commit write pdb_label_counts
# or the node epoch in a schema the caller chose, as the table's owner.
# There is no such setting: the extension's schema is the one pg_extension
# records.
#
# WHAT IT FLAGS (anywhere under src/)
#
#   LookupExplicitNamespace("public"   -- a lookup through public
#   get_relname_relid(..., InvalidOid) -- a lookup in namespace 0, which
#                                         never matches and hides the
#                                         fallback after it
#   plexaridb.schema_name /            -- a session setting the engine
#                                         must not define or read,
#   plexaridb_schema_name                 anywhere under src/, sql/,
#                                         enterprise/, and in
#                                         scripts/ (a lint's advice or a
#                                         cleanup that names it)
#   OpernameGetOprid(list_make1( /     -- an operator or function looked up
#   LookupFuncName(list_make1(            by a bare name, through the
#                                         session's search_path
#
# KNOWN LIMITS: it reads C source line by line, so a lookup split over
# lines or assembled from pieces is not seen; a literal "plexaridb" schema
# is accepted (the control file fixes the extension's schema to that name).
#
# Exit 0 when clean, 1 with the offending lines otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

bad=$( { grep -rn 'LookupExplicitNamespace("public"' src --include='*.c' --include='*.h' || true;
         grep -rnE 'get_relname_relid\([^;]*,[[:space:]]*InvalidOid[[:space:]]*\)' src --include='*.c' --include='*.h' || true;
         grep -rnE '(OpernameGetOprid|LookupFuncName)\([[:space:]]*list_make1\(' src --include='*.c' || true;
         grep -rnE 'plexaridb[._]schema_name' src sql enterprise scripts \
            --include='*.c' --include='*.h' --include='*.sql' --include='*.sh' \
            --exclude="$(basename "${BASH_SOURCE[0]}")" || true; } )
if [ -n "$bad" ]; then
    echo "check-store-relation-lookup: a relation resolved outside the extension's schema -- open it through pdb_relid():"
    echo "$bad"
    exit 1
fi
echo "check-store-relation-lookup: every relation the engine opens by name resolves in the extension's schema"
