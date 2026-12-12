#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-edge-view-ddl.sh — pdb_edges is a VIEW over the split edge row:
# catch code that treats it as a table.
#
# WHY THIS EXISTS
#
# An edge row is split across two tables (pdb_edges_topology and
# pdb_edge_payload), and pdb_edges is the view over them.  So DDL and
# table-only DML addressed to the name pdb_edges is a runtime error that
# no compiler sees, and it can hide anywhere SQL is written -- C, the
# extension SQL, the runtime modules, the enterprise tree, the tests and
# the isolation specs -- until the statement runs.  The shapes:
#
#   CREATE INDEX ... ON pdb_edges            an index goes on a base table
#   CREATE POLICY ... ON pdb_edges           row-level security (RLS) lives on the base tables
#   ALTER TABLE pdb_edges ...                 no triggers/RLS/fillfactor on a view
#   ANALYZE / VACUUM ... pdb_edges            "cannot analyze non-tables"
#   TRUNCATE ... pdb_edges                    views do not truncate
#   INSERT INTO pdb_edges ... ON CONFLICT     views take no conflict target
#   ... FROM pdb_edges ... FOR UPDATE         the payload side is nullable
#   tablename = 'pdb_edges' in pg_indexes /   metadata probes answer nothing
#     pg_stat_user_tables / pg_stats
#   REFERENCES pdb_edges(                     a foreign key needs a table
#   CREATE TRIGGER ... ON pdb_edges           only the view's own INSTEAD OF /
#                                             AFTER STATEMENT pair (001_schema)
#   DELETE FROM pdb_edge_type_counts          the type catalog is what the
#                                             topology rows' ids point at
#
# Plain SELECT / INSERT / UPDATE / DELETE through the view are fine and are
# not matched.  Comments and string prose are skipped where the shape allows.
#
# Allowlist entries name the places that legitimately spell one of these
# shapes (the view's own definition and triggers, the migration that moves
# the topology into the store, this script, and the regress test that
# checks the view refuses ON CONFLICT).  The run fails when an entry no
# longer exists.
#
# Exit 0 clean, 1 on any hit.

set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

# Files whose matches are the view's own machinery.
ALLOW=(
    "sql/extension/001_schema.sql"          # the view, its INSTEAD OF / AFTER triggers
    "sql/migrations/topology_tam.sql"      # the swap: addresses the heap shapes it retires
    "sql/extension/versions"                # generated bundle (mirrors 001)
    "scripts/check-edge-view-ddl.sh"        # this file
    "test/sql/plexaridb_edge_split.sql"     # pins the view's refusal of ON CONFLICT (edge_id)
)

rc=0
for e in "${ALLOW[@]}"; do
    if [ ! -e "$e" ]; then
        echo "check-edge-view-ddl: allowlist entry no longer exists: $e" >&2
        rc=1
    fi
done

filter_allow() {
    local line keep
    while IFS= read -r line; do
        keep=1
        for a in "${ALLOW[@]}"; do
            case "$line" in "$a"*) keep=0; break;; esac
        done
        [ $keep -eq 1 ] && printf '%s\n' "$line"
    done
}

# Shapes, as extended regexes over source text.  \b keeps pdb_edges_topology
# and pdb_edge_payload out.
SHAPES=(
    'CREATE (UNIQUE )?INDEX[^;]* ON (plexaridb\.)?pdb_edges\b'
    'CREATE POLICY[^;]* ON (plexaridb\.)?pdb_edges\b'
    'ALTER TABLE (plexaridb\.)?pdb_edges\b'
    '(ANALYZE|VACUUM)[^;]*\bpdb_edges\b'
    'TRUNCATE[^;]*\bpdb_edges\b'
    "(tablename|relname) *= *'pdb_edges'"
    "(tablename|relname) IN \([^)]*'pdb_edges'"
    'REFERENCES (plexaridb\.)?pdb_edges *\('
    'CREATE (CONSTRAINT )?TRIGGER[^;]* ON (plexaridb\.)?pdb_edges\b'
    '(DELETE FROM|TRUNCATE) +(plexaridb\.)?pdb_edge_type_counts\b'
    # The topology is a pdb_graph_am table -- no B-tree, no key to
    # reference, no conflict target, no physical rewrite.
    'REFERENCES (plexaridb\.)?pdb_edges_topology *\('
    '(VACUUM FULL|CLUSTER)[^;]*\bpdb_edges_topology\b'
    'INSERT INTO (plexaridb\.)?pdb_edges_topology\b[^;]*ON CONFLICT'
)

# Statement-spanning shapes: the table name and the offending clause sit on
# different lines (C string fragments, multi-line SQL), so these match the
# file as one record and report the file.
MULTILINE_SHAPES=(
    # a CREATE INDEX on the topology that is not pdb_graph_idx
    'CREATE (UNIQUE )?INDEX[^;]*ON (plexaridb\.)?pdb_edges_topology\b(?![^;]*USING pdb_graph_idx)[^;]*;'

    'INSERT INTO (plexaridb\.)?pdb_edges\b[^;]*ON CONFLICT *\('
    'FROM (plexaridb\.)?pdb_edges\b[^;]*FOR (UPDATE|SHARE|NO KEY UPDATE)'
)

TREES=(src sql/extension sql/modules enterprise/sql contracts test/sql test/isolation/specs test/tap bench drivers scripts tck tools)
# Tests register their own types and remove them on cleanup; the catalog
# rule (last shape) is for engine and module code.
CATALOG_TREES=(src sql/extension sql/modules enterprise/sql contracts)

hits=0
for shape in "${SHAPES[@]}"; do
    case "$shape" in *pdb_edge_type_counts*) trees=("${CATALOG_TREES[@]}");; *) trees=("${TREES[@]}");; esac
    out="$(grep -rnE --include='*.c' --include='*.h' --include='*.sql' --include='*.spec' \
               --include='*.sh' --include='*.py' --include='*.pl' -- "$shape" "${trees[@]}" 2>/dev/null \
           | grep -vE '^[^:]+:[0-9]+:\s*(--|/?\*|#|//)' \
           | filter_allow)"
    if [ -n "$out" ]; then
        echo "shape: $shape"
        echo "$out" | sed 's/^/  /' | cut -c1-160
        hits=$((hits + $(echo "$out" | wc -l)))
    fi
done

for shape in "${MULTILINE_SHAPES[@]}"; do
    out="$(grep -rlPz --include='*.c' --include='*.h' --include='*.sql' --include='*.spec' \
               --include='*.sh' --include='*.py' --include='*.pl' -- "$shape" "${TREES[@]}" 2>/dev/null \
           | filter_allow)"
    if [ -n "$out" ]; then
        echo "shape (statement-spanning): $shape"
        echo "$out" | sed 's/^/  /'
        hits=$((hits + $(echo "$out" | wc -l)))
    fi
done

if [ $hits -gt 0 ]; then
    echo "check-edge-view-ddl: $hits statement(s) still address pdb_edges as a table." >&2
    echo "  pdb_edges is a view: put indexes, policies, triggers, ANALYZE," >&2
    echo "  TRUNCATE, FOR UPDATE and metadata probes on pdb_edges_topology /" >&2
    echo "  pdb_edge_payload; never delete from pdb_edge_type_counts." >&2
    exit 1
fi
[ $rc -eq 0 ] && echo "check-edge-view-ddl: OK"
exit $rc
