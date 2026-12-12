#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-index-manifest.sh — the generated index SQL matches sql/indexes.toml,
# and nothing outside the manifest declares a core-table index.
#
# WHY THIS EXISTS
#
# The manifest is the only place that decides which indexes exist on the
# core tables; independent lists of the same indexes drift apart and
# disagree.  Two ways that could quietly stop being true:
#
#   1. Someone edits sql/generated/*.sql by hand.  The next build reverts it,
#      silently, and the change is lost -- or worse, is not reverted because
#      nobody reruns the build, and the manifest and the install path
#      diverge.
#   2. Someone adds a CREATE INDEX on a core table to a schema file directly,
#      making that file a second index list.
#
# Both are checked here.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail=0

# --- 1. generated files are current -----------------------------------------
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for f in sql/generated/indexes.sql; do
    [ -f "$f" ] || { echo "check-index-manifest: missing $f — run tools/build_index_sql.sh"; fail=1; }
    cp "$f" "$tmp/$(basename "$f").before" 2>/dev/null || true
done

bash tools/build_index_sql.sh >/dev/null

for f in sql/generated/indexes.sql; do
    b="$tmp/$(basename "$f").before"
    if [ -f "$b" ] && ! diff -q "$b" "$f" >/dev/null 2>&1; then
        echo "check-index-manifest: $f is stale — regenerated output differs."
        echo "  Run tools/build_index_sql.sh and commit the result."
        diff -u "$b" "$f" | sed -n '1,20p'
        fail=1
    fi
done

# --- 2. no core-table CREATE INDEX outside the manifest ---------------------
# Scope: the two schema files the manifest generates into, and only
# UNCONDITIONAL top-level DDL there.  Deliberately NOT the whole tree:
#
#   - optional indexes created on demand are legitimate and must stay
#     (PostGIS geom, pgvector hnsw/ivfflat -- created by a setup function
#     when the user opts in, not by every install)
#   - advisory strings ("'suggestion', 'CREATE INDEX ...'") are text, not DDL
#   - EXECUTE format(...) inside a function body runs when called, not at
#     install
#
# What this catches: a hand-written CREATE INDEX in a schema file, which
# makes that file a second index list (case 2 above).
stray=""
for f in sql/extension/001_schema.sql sql/modules/core/schema.sql; do
    [ -f "$f" ] || continue
    hits=$(grep -nE "^[[:space:]]*CREATE INDEX" "$f" || true)
    [ -n "$hits" ] && stray="$stray$f: $hits"$'\n'
done

if [ -n "${stray// /}" ]; then
    echo "check-index-manifest: hand-written CREATE INDEX in a generated schema file:"
    echo "$stray" | sed '/^$/d' | sed 's/^/  /'
    echo
    echo "These files carry @@PDB_GENERATED_INDEXES@@ instead.  Add the index"
    echo "to sql/indexes.toml with a reason and run tools/build_index_sql.sh."
    fail=1
fi

# --- 3. core-table index NAMES resolve against the manifest -----------------
# Tests and scripts name indexes by hand, and nothing else reconciles those
# names with the manifest.  The bug class: a REMOVED manifest name
# re-appearing inside a CREATE INDEX (a loader whose rebuild list is its own
# index list re-creates idx_pdb_edges_from/_to on every load).
#
# Rule: every literal of the manifest-owned families
# (idx_pdb_{nodes,edges,node_graphs,edge_scope}_*) found in tests, live SQL,
# bench and scripts must resolve to: a manifest name, a name some scanned file
# actually CREATEs (opt-in feature indexes, test-local indexes), or a
# removed-list name in a non-CREATE context (absence assertions and IF EXISTS
# advisories are legitimate; creating one is the defect).  Trailing-underscore
# literals are dynamic name prefixes ('idx_pdb_nodes_label_' || x) and are
# skipped.  sql/extension/versions/ is frozen history and out of scope.
# Line-based CREATE detection: a name on a different line from its CREATE
# INDEX is not caught -- accepted, nothing in-tree writes DDL that way.
manifest_names=$(grep -oE '^name[[:space:]]*=[[:space:]]*"idx_[a-z_]+"' sql/indexes.toml | grep -oE 'idx_[a-z_]+')
removed_names=$(grep -oE '^# idx_pdb_[a-z_]+' sql/indexes.toml | grep -oE 'idx_pdb_[a-z_]+' | sort -u)

scan_files=$(
    { ls test/sql/*.sql sql/extension/*.sql 2>/dev/null;
      find sql/modules bench scripts tools -type f \( -name '*.sql' -o -name '*.sh' \) 2>/dev/null; } | sort -u
)

# Extract maximal matches INCLUDING a trailing underscore, then drop those:
# 'idx_pdb_nodes_label_' || x is a dynamic prefix, not a name, and trimming
# the underscore instead would fabricate a phantom name to fail on.
fam='idx_pdb_(nodes|edges|node_graphs|edge_scope)_[a-z_]*'
created=$(grep -hE "CREATE INDEX" $scan_files 2>/dev/null | grep -oE "$fam" | grep -v '_$' | sort -u)

# A file may declare names it obtains dynamically (a helper function that
# EXECUTEs format() -- invisible to line-based CREATE detection) with:
#     -- index-name-check: allow idx_pdb_...
allowed=$(grep -hE 'index-name-check: allow idx_pdb_[a-z_]+' $scan_files 2>/dev/null | grep -oE 'idx_pdb_[a-z_]+$' | sort -u)

refs_fail=""
for name in $(grep -hoE "$fam" $scan_files 2>/dev/null | grep -v '_$' | sort -u); do
    echo "$allowed" | grep -cx "$name" >/dev/null && continue
    if echo "$removed_names" | grep -cx "$name" >/dev/null; then
        if echo "$created" | grep -cx "$name" >/dev/null; then
            files=$(grep -lE "CREATE INDEX[^;]*$name([^a-z_]|\$)" $scan_files 2>/dev/null | tr '\n' ' ')
            refs_fail="$refs_fail  $name: REMOVED from the manifest but still CREATEd in: $files"$'\n'
        fi
    elif ! echo "$manifest_names" | grep -cx "$name" >/dev/null && ! echo "$created" | grep -cx "$name" >/dev/null; then
        files=$(grep -lE "$name([^a-z_]|\$)" $scan_files 2>/dev/null | tr '\n' ' ')
        refs_fail="$refs_fail  $name: resolves to nothing (not in manifest, never created) in: $files"$'\n'
    fi
done

if [ -n "${refs_fail// /}" ]; then
    echo "check-index-manifest: core-table index names that do not resolve:"
    echo "$refs_fail" | sed '/^$/d'
    echo "Fix the reference, or add the index to sql/indexes.toml with a reason."
    fail=1
fi

if [ "$fail" -eq 0 ]; then
    n=$(grep -c '^\[\[index\]\]' sql/indexes.toml)
    echo "check-index-manifest: OK ($n indexes, generated files current, no strays, names resolve)"
fi
exit "$fail"
