#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# PlexariDB Performance Benchmarks
# Usage: ./bench/run.sh [test_name]
#
# Engine microbenchmarks live in bench/micro/. A test_name may be given with
# or without the bench_ prefix (e.g. "edge_filter_pushdown" or
# "bench_edge_filter_pushdown").
set -e

MICRO_DIR="bench/micro"

if [ -n "$1" ]; then
    # Resolve a named test: try as-is, then with the bench_ prefix.
    for cand in "$MICRO_DIR/$1.sh" "$MICRO_DIR/bench_$1.sh"; do
        if [ -f "$cand" ]; then
            bash "$cand"
            exit $?
        fi
    done
    echo "No such benchmark: $1 (looked in $MICRO_DIR/)" >&2
    exit 1
else
    echo "=== PlexariDB Benchmarks ==="
    pass=0; fail=0
    for f in "$MICRO_DIR"/bench_*.sh; do
        [ -f "$f" ] || continue
        name=$(basename "$f" .sh)
        if timeout 120 bash "$f" > /dev/null 2>&1; then
            echo "  PASS: $name"; pass=$((pass+1))
        else
            echo "  FAIL: $name"; fail=$((fail+1))
        fi
    done
    echo "Results: $pass passed, $fail failed"
fi
