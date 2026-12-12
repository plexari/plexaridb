#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Run vendor comparison benchmarks
#
# Usage:
#   ./bench/compare.sh                                  # PlexariDB (Bolt) vs Neo4j
#   ./bench/compare.sh --workload pagerank_small         # Single workload
#   ./bench/compare.sh --native                          # Include native psycopg2 numbers
#   ./bench/compare.sh --vendors plexaridb-bolt,neo4j,memgraph  # Custom set
#   ./bench/compare.sh --list                            # List workloads
#
# The default comparison uses Bolt protocol for both PlexariDB and Neo4j,
# ensuring a fair apples-to-apples benchmark (same driver, same wire format).
# Add --native to also show PlexariDB's native psycopg2 performance.

set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BENCH_DIR="$SCRIPT_DIR/comparisons"
RESULTS_DIR="$SCRIPT_DIR/results"
mkdir -p "$RESULTS_DIR"

# Defaults: Bolt-vs-Bolt for fair comparison
VENDORS="${BENCH_VENDORS:-plexaridb-bolt,neo4j}"
WORKLOAD="${BENCH_WORKLOAD:-pagerank_small}"
INCLUDE_NATIVE=false

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --workload NAME        Workload to run (default: pagerank_small)"
    echo "  --vendors V1,V2,...    Databases to compare (default: plexaridb-bolt,neo4j)"
    echo "  --native               Also run PlexariDB native (psycopg2) for comparison"
    echo "  --list                 List available workloads"
    echo "  --help                 Show this help"
    echo ""
    echo "Available vendors: plexaridb (native), plexaridb-bolt, neo4j, memgraph, age"
    echo ""
    echo "Examples:"
    echo "  $0                                              # Fair Bolt comparison"
    echo "  $0 --native                                     # Include native numbers"
    echo "  $0 --workload ldbc_snb                           # LDBC benchmark (SF1 default)"
    echo "  $0 --vendors plexaridb-bolt,neo4j,memgraph       # Three-way"
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --vendors) VENDORS="$2"; shift 2 ;;
        --workload) WORKLOAD="$2"; shift 2 ;;
        --native) INCLUDE_NATIVE=true; shift ;;
        --list) python3 "$BENCH_DIR/benchmark.py" --list; exit 0 ;;
        --help|-h) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# If --native, prepend plexaridb to the vendor list
if [ "$INCLUDE_NATIVE" = true ]; then
    VENDORS="plexaridb,$VENDORS"
fi

TIMESTAMP=$(date +%Y%m%d_%H%M%S)

echo "=== PlexariDB Benchmark Comparison ==="
echo "Workload: $WORKLOAD"
echo "Vendors:  $VENDORS"
echo ""

# Run each vendor
IFS=',' read -ra VENDOR_LIST <<< "$VENDORS"
RESULT_FILES=()

for vendor in "${VENDOR_LIST[@]}"; do
    RESULT_FILE="$RESULTS_DIR/${vendor}_${WORKLOAD}_${TIMESTAMP}.json"
    python3 "$BENCH_DIR/benchmark.py" "$vendor" --workload "$WORKLOAD" \
        --export "$RESULT_FILE" || {
        echo "WARN: $vendor failed, skipping"
        continue
    }
    RESULT_FILES+=("${vendor}:${RESULT_FILE}")
    echo ""
done

# Compare results
if [ ${#RESULT_FILES[@]} -ge 2 ]; then
    REPORT="$RESULTS_DIR/comparison_${WORKLOAD}_${TIMESTAMP}.md"
    python3 "$BENCH_DIR/compare_results.py" "${RESULT_FILES[@]}" \
        --export "$REPORT" 2>&1
    echo ""
    echo "Markdown report saved: $REPORT"
elif [ ${#RESULT_FILES[@]} -eq 1 ]; then
    echo "Only 1 vendor completed. Need at least 2 to compare."
else
    echo "No vendors completed successfully."
fi
