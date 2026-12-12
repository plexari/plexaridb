#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-membership-predicates.sh — graph membership is decided only by the
# one membership layer, never by a predicate written by hand.
#
# Graph membership may be rendered into SQL only by pdb_scope_clause()
# (C) or the pdb_*_in_graph* helpers (SQL).  This gate fails the build
# when a scope predicate is written by hand:
#
#   1. An advisory-column read predicate (graph_id = ...) against
#      pdb_nodes/pdb_edges anywhere: src/, sql/, test/sql/.  The columns
#      are write-only provenance.
#   2. A junction READ (SELECT/JOIN on pdb_node_graphs/pdb_edge_scope)
#      in src/ or sql/ outside the allowlisted membership layer.
#      Junction WRITES (INSERT/DELETE) are maintenance and stay legal.
#      Tests may read the junctions directly: inspecting membership
#      state is what a membership test does; what tests must not do is
#      filter data reads by the advisory columns (rule 1 covers that).
#   3. The default-graph bit (in_default) spelled anywhere in
#      src/ or sql/ outside the same layer -- reads and writes alike.
#
# Every allowlist entry is the membership layer itself or a bulk loader
# of it; anything else added here needs a design review.

set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0

note() { echo "check-membership-predicates: $*" >&2; }

# --- Rule 1: advisory-column read predicates -------------------------------
# Matches graph_id used as a comparison in SQL text near pdb_nodes/pdb_edges
# reads.  The pdb_schema_constraints / pdb_graphs / mapped-graph catalogs
# keep their own graph_id columns — only the two row tables are protected,
# so the scan keys on alias-style and bare column comparisons that the row
# tables use.
COLUMN_ALLOW=(
    "src/engine/storage/plexaridb.c"          # the builder itself
    "sql/extension/001_schema.sql"            # backfill seeds FROM the column
    "sql/extension/015_multigraph_ops.sql"    # backfill/maintenance layer
    "sql/extension/012_mapped_graph.sql"    # bulk (re)build DML, write-side
    "sql/extension/016_mapped_graph_incremental.sql"
    "sql/extension/008_extended_functions.sql"  # bulk-replace victim
                                              # selection (write-side DML
                                              # over its own column-scoped
                                              # load; not a read path)
    "sql/extension/versions"                  # generated bundle
    "sql/migrations"                          # one-off schema migrations
                                              # (copy the column table to
                                              # table, never read it)
    # The store-backed topology row's provenance travels with the edge
    # through the delta, the WAL record and the journal into the store, as
    # a struct field copied by value -- never as a predicate.
    "src/engine/csr/graph_store.c"
    "src/engine/wal/pdb_csr_rmgr.c"
)

# --- Staleness guard: an allowlisted path that no longer exists means the
# allowlist has drifted from the tree; fail loudly instead of silently
# shrinking coverage.
check_allowlist_exists() {
    local name="$1[@]"
    local -a entries=("${!name}")
    local e
    for e in "${entries[@]}"; do
        if [ ! -e "$e" ]; then
            note "allowlist entry no longer exists: $e (update the allowlist)"
            fail=1
        fi
    done
}

# The alias pattern matches the class, not a list of spellings: an
# enumeration of %d-suffixed aliases (e_chain_%d, e_sib_%d, ...) misses
# bare e%d, and a hand-written EXISTS { } then answers membership from the
# advisory column without this gate seeing it.  [a-z_]+%d covers every
# such alias, where a list of spellings would miss the next new one.
col_hits=$(grep -rnE '(^|[^_a-zA-Z])(e[0-9]*|n[0-9]*|ex|ec|src|dst|nsrc|n_src|n_dst|_s|_aj|_ajn|[a-z_]+%d|pdb_nodes|pdb_edges)\.graph_id[[:space:]]*=' \
        src/engine src/services src/query src/runtime sql test/sql \
        --include='*.c' --include='*.h' --include='*.sql' 2>/dev/null)
bare_hits=$(grep -rnE 'FROM[[:space:]]+pdb_(nodes|edges)[^;]{0,120}WHERE[^;]{0,120}[^.a-zA-Z_]graph_id[[:space:]]*=' \
        src/engine src/services src/query src/runtime sql test/sql \
        --include='*.c' --include='*.h' --include='*.sql' 2>/dev/null)

filter_allow() {
    local allow_var_name="$1[@]"
    local -a allow=("${!allow_var_name}")
    local line f keep
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        f="${line%%:*}"
        keep=1
        for a in "${allow[@]}"; do
            case "$f" in "$a"*) keep=0 ;; esac
        done
        # Write-side DML and catalog tables are not read predicates;
        # comment lines are not code.
        case "$line" in
            *"INSERT INTO"*) keep=0 ;;
            *"DELETE FROM pdb_nodes"*|*"DELETE FROM pdb_edges"*) keep=0 ;;
            *pdb_schema_constraints*|*pdb_graphs*|*pdb_mapped*|*pdb_label_counts*) keep=0 ;;
        esac
        body="${line#*:}"; body="${body#*:}"
        trimmed="${body#"${body%%[![:space:]]*}"}"
        case "$trimmed" in
            "*"*|"--"*|"#"*|"/*"*) keep=0 ;;
        esac
        [ "$keep" = 1 ] && echo "$line"
    done
}

viol=$(printf '%s\n%s\n' "$col_hits" "$bare_hits" | sort -u | filter_allow COLUMN_ALLOW)
if [ -n "$viol" ]; then
    note "advisory graph_id column used as a read predicate (use pdb_scope_clause / pdb_*_in_graph_id):"
    echo "$viol" >&2
    fail=1
fi

# --- Rule 2: hand-written junction reads in src/ and sql/ ------------------
# Allowlist growth policy: every entry names an exact file (the staleness
# guard below fails the gate if one disappears).  A new entry needs the
# same justification as the existing ones: either it IS the membership
# layer, or it provably cannot call the builder (the only accepted case:
# libpq worker threads, where the builder's fast-path probe has no SPI).
# An addition gets the review a schema change gets.
JUNCTION_ALLOW=(
    "src/engine/storage/plexaridb.c"          # pdb_scope_clause / _param / _join
    "src/engine/csr/graph_store.c"            # bulk-loads the junction sets
                                              # join with the ?graph=-resolved
                                              # graph_id
    "sql/extension/001_schema.sql"            # junction DDL + triggers
    "sql/extension/015_multigraph_ops.sql"    # membership helpers/maintenance
    "sql/extension/012_mapped_graph.sql"    # bulk scope population
    "sql/extension/016_mapped_graph_incremental.sql"
    "sql/extension/008_extended_functions.sql"      # bulk-replace GC (write-side)
    "sql/extension/023_apoc_create_merge_procs.sql"  # header comment only
    "sql/extension/versions"                  # generated bundle
    "sql/modules"                             # runtime-loaded copies of the above
)

check_allowlist_exists COLUMN_ALLOW
check_allowlist_exists JUNCTION_ALLOW

junc_hits=$(grep -rnE '(SELECT[^;]{0,80}FROM[[:space:]]+pdb_(node_graphs|edge_scope)|JOIN[[:space:]]+pdb_(node_graphs|edge_scope))' \
        src/engine src/services src/query src/runtime sql \
        --include='*.c' --include='*.h' --include='*.sql' 2>/dev/null)

# Scope-derivation INSERTs join the node junction under the canonical
# ng_from/ng_to aliases; that is write-side maintenance, not a read.
viol2=$(printf '%s\n' "$junc_hits" | grep -v "ng_from\|ng_to" | filter_allow JUNCTION_ALLOW)
if [ -n "$viol2" ]; then
    note "hand-written junction read outside the membership layer (use pdb_scope_clause / pdb_*_in_graph_id):"
    echo "$viol2" >&2
    fail=1
fi

# --- Rule 3: hand-written default-graph bit reads --------------------------
# pdb_nodes.in_default / pdb_edges.in_default is the default graph's
# membership fact.  It is rendered by the same layer as the
# junction reads (rule 2) and nowhere else: a query that spells
# `in_default` by hand is the bit-encoding twin of a hand-written junction
# join, and drifts the same way.  Writes (the insert hooks, the membership
# primitives, the DELETE paths) live in the allowlisted layer too.
BIT_ALLOW=(
    "src/include/plexaridb.h"                 # PDB_SCOPE_MEMBER_COL/_LOOKUP:
                                              # the spelling emitters carry
                                              # through derived tables
    "src/engine/storage/plexaridb.c"          # pdb_scope_clause family
    "src/engine/csr/graph_store.c"            # store build filter (heap attr)
    "src/query/cypher/cypher_exec_mutate.c"   # DELETE: membership removal
    "sql/extension/001_schema.sql"            # column + insert hooks
    "sql/extension/015_multigraph_ops.sql"    # membership primitives, GC, migrate
    "sql/extension/008_extended_functions.sql"  # bulk-load membership (write-side)
    "sql/extension/versions"                  # generated bundle
    "sql/modules"                             # runtime-loaded copies
    "sql/migrations"                          # schema migrations copy the bit table to table
    "src/engine/storage/graph_dump.c"         # pg_dump's carrier: copies the bit
                                              # verbatim and compares the bit
                                              # the restore derived with it
                                              # (check-dump-carrier.sh);
                                              # never a read path's filter
    # The store-backed topology row carries the bit through the WAL
    # record and the delta into the store; the access method reads and
    # writes it as the row's sixth attribute; the edge view's triggers
    # pass it to the delta unchanged.  None of them filters by it.
    "src/engine/wal/pdb_csr_rmgr.c"
    "src/engine/tam/graph_tam.c"
    "src/engine/tam/graph_index_am.c"         # the by-id row copied from the base
    "sql/extension/002_core_crud.sql"
    # Declared constraints: a write's check reads the written row's own
    # bit, as the access method does, to decide whether a constraint
    # declared in the default graph governs it.  The rule: a constraint
    # governs the rows of the graph it was declared in -- the default
    # graph's rows by their bit, a named graph's by the graph they were
    # created in.  CREATE CONSTRAINT's check of existing rows lives here
    # too, beside the rule it applies.
    "src/engine/storage/graph_constraints.c"
)
check_allowlist_exists BIT_ALLOW

bit_hits=$(grep -rnE '(^|[^a-zA-Z_])in_default([^a-zA-Z_]|$)' \
        src/engine src/services src/query src/runtime sql \
        --include='*.c' --include='*.h' --include='*.sql' 2>/dev/null)
viol3=$(printf '%s\n' "$bit_hits" | filter_allow BIT_ALLOW)
if [ -n "$viol3" ]; then
    note "in_default read or written outside the membership layer (use pdb_scope_clause / pdb_*_in_graph_id / the membership primitives):"
    echo "$viol3" >&2
    fail=1
fi

if [ "$fail" = 0 ]; then
    echo "check-membership-predicates: OK"
fi
exit $fail
