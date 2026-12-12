#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A graph registered over PostgreSQL tables is a mapped graph.  It was
# called an adaptive graph before the first release, and that name is gone
# from every identifier, file name, message and document.  This check fails
# when the old word comes back as a name for the feature.
#
# The word stays where it means something else: a traversal cap, a drain
# loop, a logging threshold or a configuration that adapts to the size of
# its input.  Those places are listed below, each by file and by the phrase
# it may use.  The changelog, the project history and recorded benchmark
# runs describe the past and keep the name they were written with, as do
# the records of the last release's surface (released_surface.txt).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# Files that describe the past, or that are not the product; this check, and
# the test that plants the old name to prove this check catches it.
HISTORY_PATHS=(
    ':!CHANGELOG.md' ':!HISTORY.md' ':!specs' ':!bench/comparisons'
    ':!paper' ':!scripts/check-mapped-graph-name.sh' ':!scripts/check-rule-teeth.sh'
    ':!sql/generated/released_surface.txt' ':!enterprise/released_surface.txt'
)

# file <TAB> phrase: the only uses of the word allowed in that file.
ALLOWED=$(cat <<'EOF'
src/engine/storage/graph_analytics.c	*
bench/micro/bench_deep_traversal_timeout.sh	depth-adaptive
bench/micro/bench_deep_traversal_timeout.sh	Depth-adaptive
bench/micro/bench_wal_apply_latency.sh	Adaptive drain
src/engine/wal/pdb_wal_apply_worker.c	adaptive drain
src/engine/wal/pdb_wal_apply_worker.c	Adaptive drain
src/engine/wal/pdb_wal_apply_worker.c	short-circuit and adaptive
src/query/cypher/cypher_exec_traverse.c	depth-adaptive
src/query/cypher/cypher_exec_traverse.c	Depth-adaptive
src/runtime/guc/plexaridb_guc.c	(0 = adaptive)
src/runtime/guc/plexaridb_guc.c	intelligent adaptive selection
src/runtime/guc/plexaridb_guc.c	default: adaptive
src/runtime/guc/plexaridb_guc.c	min: 0 (adaptive)
EOF
)

fail=0

names=$(git ls-files -- . "${HISTORY_PATHS[@]}" | grep -i 'adaptive' || true)
if [ -n "$names" ]; then
    echo "check-mapped-graph-name: file names still say adaptive:"
    echo "$names" | sed 's/^/  /'
    fail=1
fi

hits=$(git grep -n -I -i 'adaptive' -- . "${HISTORY_PATHS[@]}" || true)
bad=""
while IFS= read -r line; do
    [ -n "$line" ] || continue
    file=${line%%:*}
    text=${line#*:*:}
    ok=0
    while IFS=$'\t' read -r afile aphrase; do
        [ "$afile" = "$file" ] || continue
        if [ "$aphrase" = "*" ]; then ok=1; break; fi
        rest=${text//"$aphrase"/}
        shopt -s nocasematch
        if [[ "$rest" != *adaptive* ]]; then ok=1; fi
        shopt -u nocasematch
        [ "$ok" = 0 ] || break
    done <<< "$ALLOWED"
    [ "$ok" = 1 ] || bad+="$line"$'\n'
done <<< "$hits"

if [ -n "$bad" ]; then
    echo "check-mapped-graph-name: the feature is a mapped graph; these lines use the old name:"
    printf '%s' "$bad" | cut -c1-160 | sed 's/^/  /'
    fail=1
fi

[ "$fail" = 0 ] || exit 1
echo "check-mapped-graph-name: OK (the old name appears only in history and in its other senses)"
