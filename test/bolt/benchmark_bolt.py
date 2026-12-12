#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PlexariDB vs Neo4j - Bolt Protocol Benchmark

Runs identical Cypher queries through both Bolt endpoints and compares
end-to-end latency, so each figure includes the standard Neo4j wire
protocol and driver; prints the per-query and total latency ratio.

Usage:
    python3 benchmark_bolt.py [--neo4j-uri bolt://localhost:7687]
                               [--pdb-uri URI]   (default: the dev container's Bolt port)
                               [--rounds N]
"""

import sys
import time
import argparse
import statistics
from neo4j import GraphDatabase

# Default URIs
import os  # noqa: E402
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
PDB_URI = f"bolt://localhost:{pdb_env.bolt_port()}"
NEO4J_URI = "bolt://localhost:7687"
AUTH = ("neo4j", "password")


def timed_query(driver, query, params=None):
    """Execute a Cypher query and return (result_rows, elapsed_ms)."""
    start = time.perf_counter()
    with driver.session() as session:
        result = session.run(query, params or {})
        rows = [dict(record) for record in result]
    elapsed = (time.perf_counter() - start) * 1000
    return rows, elapsed


def warmup(driver, label):
    """Warm up the connection pool."""
    try:
        with driver.session() as session:
            result = session.run("MATCH (n) RETURN count(n) AS cnt")
            cnt = result.single()["cnt"]
        return cnt
    except Exception as e:
        print(f"  {label}: UNAVAILABLE ({e})")
        return None


def run_benchmark(pdb_driver, neo4j_driver, rounds):
    """Run the full benchmark suite."""
    queries = [
        ("Count all nodes",
         "MATCH (n) RETURN count(n) AS cnt"),

        ("Count by label",
         "MATCH (n:Person) RETURN count(n) AS cnt"),

        ("Filter by property",
         "MATCH (n:Person) WHERE n.age > 28 RETURN n.name AS name ORDER BY name"),

        ("Traverse relationships",
         "MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN a.name AS src, b.name AS dst ORDER BY src, dst"),

        ("Aggregation (count + avg)",
         "MATCH (n:Person) RETURN count(n) AS cnt, avg(n.age) AS avg_age"),

        ("Return full nodes",
         "MATCH (n:Person) RETURN n ORDER BY n.name"),

        ("UNWIND + filter",
         "UNWIND [1,2,3,4,5,6,7,8,9,10] AS x WITH x WHERE x > 5 RETURN x AS val ORDER BY val"),

        ("Multi-hop path",
         "MATCH (a:Person)-[:KNOWS]->(b:Person) "
         "RETURN a.name AS src, collect(b.name) AS friends"),

        ("DISTINCT values",
         "MATCH (n:Person) RETURN DISTINCT n.age AS age ORDER BY age"),

        ("LIMIT + SKIP",
         "MATCH (n:Person) RETURN n.name AS name ORDER BY name SKIP 1 LIMIT 1"),
    ]

    print(f"\n{'Query':<35} {'PlexariDB':>12} {'Neo4j':>12} {'Speedup':>10}")
    print("-" * 72)

    pdb_times = []
    neo4j_times = []

    for name, query in queries:
        pdb_ms_list = []
        neo4j_ms_list = []

        for r in range(rounds):
            try:
                _, pdb_ms = timed_query(pdb_driver, query)
                pdb_ms_list.append(pdb_ms)
            except Exception:
                pdb_ms_list.append(-1)

            if neo4j_driver:
                try:
                    _, neo4j_ms = timed_query(neo4j_driver, query)
                    neo4j_ms_list.append(neo4j_ms)
                except Exception:
                    neo4j_ms_list.append(-1)

        pdb_valid = [t for t in pdb_ms_list if t >= 0]
        if not pdb_valid:
            print(f"{name:<35} {'ERROR':>12} {'---':>12} {'---':>10}")
            continue
        pdb_avg = statistics.median(pdb_valid)
        pdb_times.append(pdb_avg)

        neo4j_valid = [t for t in neo4j_ms_list if t >= 0]
        if neo4j_valid:
            neo4j_avg = statistics.median(neo4j_valid)
            neo4j_times.append(neo4j_avg)
            speedup = neo4j_avg / pdb_avg if pdb_avg > 0 else float('inf')
            print(f"{name:<35} {pdb_avg:>9.2f} ms {neo4j_avg:>9.2f} ms {speedup:>8.2f}x")
        else:
            print(f"{name:<35} {pdb_avg:>9.2f} ms {'N/A':>12} {'N/A':>10}")

    print("-" * 72)

    pdb_total = sum(pdb_times)
    if neo4j_times:
        neo4j_total = sum(neo4j_times)
        overall_speedup = neo4j_total / pdb_total if pdb_total > 0 else float('inf')
        print(f"{'TOTAL':<35} {pdb_total:>9.2f} ms {neo4j_total:>9.2f} ms {overall_speedup:>8.2f}x")
        print(f"\nPlexariDB is {overall_speedup:.2f}x faster than Neo4j through Bolt protocol")
    else:
        print(f"{'TOTAL':<35} {pdb_total:>9.2f} ms {'N/A':>12}")
        print(f"\nPlexariDB Bolt latency: {pdb_total:.2f}ms total across {len(queries)} queries")


def main():
    parser = argparse.ArgumentParser(description="PlexariDB vs Neo4j Bolt Benchmark")
    parser.add_argument("--pdb-uri", default=PDB_URI, help="PlexariDB Bolt URI")
    parser.add_argument("--neo4j-uri", default=NEO4J_URI, help="Neo4j Bolt URI")
    parser.add_argument("--rounds", type=int, default=5, help="Rounds per query")
    parser.add_argument("--pdb-only", action="store_true", help="Skip Neo4j comparison")
    args = parser.parse_args()

    print("=" * 72)
    print("PlexariDB vs Neo4j - Bolt Protocol Benchmark")
    print("=" * 72)
    print(f"Rounds per query: {args.rounds}")

    # Connect to PlexariDB
    print(f"\nConnecting to PlexariDB: {args.pdb_uri}")
    pdb_driver = GraphDatabase.driver(args.pdb_uri, auth=AUTH)
    pdb_count = warmup(pdb_driver, "PlexariDB")
    if pdb_count is None:
        print("ERROR: Cannot connect to PlexariDB Bolt server")
        return 1
    print(f"  PlexariDB: {pdb_count} nodes")

    # Connect to Neo4j (optional)
    neo4j_driver = None
    if not args.pdb_only:
        print(f"Connecting to Neo4j: {args.neo4j_uri}")
        try:
            neo4j_driver = GraphDatabase.driver(args.neo4j_uri, auth=AUTH)
            neo4j_count = warmup(neo4j_driver, "Neo4j")
            if neo4j_count is not None:
                print(f"  Neo4j: {neo4j_count} nodes")
            else:
                neo4j_driver = None
        except Exception:
            neo4j_driver = None
            print("  Neo4j: not available (skipping comparison)")

    # Run benchmark
    run_benchmark(pdb_driver, neo4j_driver, args.rounds)

    # Cleanup
    pdb_driver.close()
    if neo4j_driver:
        neo4j_driver.close()

    return 0


if __name__ == "__main__":
    sys.exit(main())
