#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# cppcheck-determinism.sh -- does lint's cppcheck give one answer?
#
# Usage: scripts/ci/cppcheck-determinism.sh [--load] [RUNS]
#
# Runs cppcheck with scripts/ci/lint.sh's own flags over the tracked C
# sources RUNS times (default 20) in the development container, and
# compares each run's findings and unmatched suppressions with the
# first's.  Any difference fails.  With --load, each run is confined to two
# processor cores beside six busy loops on those cores, which slows cppcheck
# several times over without taking the rest of the host from other work.
# A run takes under a minute quiet and about four minutes with --load.
#
# Run it when CPPCHECK_FLAGS changes: lint fails on any finding, so flags
# under which cppcheck's answer varies make the lint fail at random.  When
# every run agrees it prints the stamp of the flags it ran, a checksum of
# lint.sh's CPPCHECK_FLAGS block, for CPPCHECK_FLAGS_AGREED in lint.sh;
# scripts/check-cppcheck-flags-stamp.sh fails while the two differ.

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOAD=false
if [ "${1:-}" = "--load" ]; then LOAD=true; shift; fi
RUNS="${1:-20}"
cd "$PROJECT_ROOT" || exit 1

eval "$(sed -n '/^CPPCHECK_FLAGS="/,/"$/p' scripts/ci/lint.sh)"
FLAGS=$(tr -d '\\\n' <<< "$CPPCHECK_FLAGS")
FILES=$(git ls-files 'src/*.c' | tr '\n' ' ')
PIN=""
if $LOAD; then
    PIN="taskset -c 0,1"
    docker exec -d "$CONTAINER_NAME" sh -c \
        'for j in 1 2 3 4 5 6; do taskset -c 0,1 sh -c "while :; do :; done # cppcheck-determinism load" & done; wait'
    trap 'docker exec "$CONTAINER_NAME" pkill -f "[c]ppcheck-determinism load" || true' EXIT
fi

first=""
differ=0
for i in $(seq 1 "$RUNS"); do
    t0=$(date +%s)
    out=$(git ls-files -z 'src/*.c' 'src/*.h' tools/cppcheck/postgres.cfg | tar --null -T - -cf - \
        | docker exec -i "$CONTAINER_NAME" bash -c \
            'd=$(mktemp -d) && tar -xf - -C "$d" && cd "$d" && '"$PIN"' cppcheck '"$FLAGS $FILES"' 2>&1; rm -rf "${d:?}"')
    # Workers report in any order, so the lines are sorted before comparing.
    got=$(grep -E '^(src/[^ ]+:[0-9]+:[0-9]+: (error|warning|performance):|.*\[unmatchedSuppression\]$|cppcheck: )' \
        <<< "$out" | sort)
    echo "run $i: $(( $(date +%s) - t0 ))s, $(grep -c . <<< "$got") lines, $(md5sum <<< "$got" | cut -c1-8)"
    if [ "$i" -eq 1 ]; then
        first="$got"
        [ -n "$got" ] && printf '%s\n' "$got" | sed 's/^/    /'
    elif [ "$got" != "$first" ]; then
        differ=$((differ + 1))
        diff <(printf '%s\n' "$first") <(printf '%s\n' "$got") | sed 's/^/    /'
    fi
done

if [ "$differ" -ne 0 ]; then
    echo "cppcheck-determinism: $differ of $RUNS runs differ from the first"
    exit 1
fi
echo "cppcheck-determinism: OK -- $RUNS runs agree"
echo "stamp for scripts/ci/lint.sh: CPPCHECK_FLAGS_AGREED=$(sed -n '/^CPPCHECK_FLAGS="/,/"$/p' scripts/ci/lint.sh | md5sum | cut -c1-32)"
