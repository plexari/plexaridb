#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run performance benchmark and check thresholds
set -e
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "=== Performance Benchmark ==="

THRESHOLD=500
STRICT=${EVAL_STRICT:-0}
TMPFILE=$(mktemp)
# The file runs in a database of its own, created here and dropped on exit:
# it builds its graph from a fresh install, and the extension is never
# dropped outside a TAP cluster.
BENCH_DB="pdb_bench_ci_$$"
cleanup() {
    rm -f "$TMPFILE"
    run_psql "DROP DATABASE IF EXISTS $BENCH_DB" "postgres" >/dev/null 2>&1 || true
}
trap cleanup EXIT
run_psql "CREATE DATABASE $BENCH_DB" "postgres" >/dev/null

# Run benchmark_ci.sql and capture output to temp file
run_sql_file "test/benchmark_ci.sql" "$BENCH_DB" > "$TMPFILE" 2>&1 || {
    echo "FAIL: Benchmark SQL failed to execute"
    tail -10 "$TMPFILE"
    exit 1
}

# Parse NOTICE lines for metric_ms values
VIOLATIONS=0
METRICS=0
while IFS= read -r line; do
    if [[ "$line" =~ NOTICE:\ +([a-z_0-9]+)_ms:\ +([0-9]+) ]]; then
        NAME="${BASH_REMATCH[1]}"
        MS="${BASH_REMATCH[2]}"
        ((METRICS++)) || true
        if [ "$MS" -gt "$THRESHOLD" ]; then
            echo "WARN: REGRESSION ${NAME} = ${MS}ms (threshold: ${THRESHOLD}ms)"
            ((VIOLATIONS++)) || true
        else
            echo "PASS: ${NAME} = ${MS}ms"
        fi
    fi
done < "$TMPFILE"

if [[ "$METRICS" -eq 0 ]]; then
    echo "WARN: No benchmark metrics found in output"
fi

if [[ "$VIOLATIONS" -gt 0 ]]; then
    if [[ "$STRICT" -eq 1 ]]; then
        echo "FAIL: $VIOLATIONS benchmark(s) exceeded ${THRESHOLD}ms threshold (strict mode)"
        exit 1
    else
        echo "WARN: $VIOLATIONS benchmark(s) exceeded ${THRESHOLD}ms threshold"
    fi
fi

echo "PASS: Benchmark complete ($METRICS metrics checked)"
