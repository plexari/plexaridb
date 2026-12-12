#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PlexariDB Professional Benchmark Framework
Main benchmark orchestrator inspired by Memgraph's benchgraph

Usage:
    python3 benchmark.py plexaridb-docker benchmarks "pagerank_small/*/*/*" --export-results results.json
    python3 benchmark.py neo4j-docker benchmarks "pagerank_medium/*/*/*" --export-results neo4j_results.json
"""

import argparse
import contextlib
import importlib
import json
import time
import sys
import os
from typing import Dict, List, Any
from datetime import datetime

# Add this directory to path so workloads/runners packages are importable
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from workloads.base import BenchmarkContext, Workload
from runners.base import DatabaseRunner
from display import (
    BenchmarkProgress,
    Spinner,
    print_vendor_summary,
    print_comparison_table,
)


def _snake_to_pascal(s):
    """Convert snake_case to PascalCase: 'real_world' -> 'RealWorld'"""
    return "".join(word.capitalize() for word in s.split("_"))


# Map from workload prefix to (module_path, class_prefix)
_WORKLOAD_PREFIXES = [
    ("pagerank_", "workloads.pagerank", "PageRank"),
    ("betweenness_", "workloads.centrality", "BetweennessCentrality"),
    ("closeness_", "workloads.centrality", "ClosenessCentrality"),
    ("degree_", "workloads.centrality", "DegreeCentrality"),
    ("bfs_", "workloads.traversal", "BfsTraversal"),
    ("dfs_", "workloads.traversal", "DfsTraversal"),
    ("shortest_path_", "workloads.traversal", "ShortestPath"),
    ("k_hop_", "workloads.traversal", "KHopNeighbors"),
    ("traversal_", "workloads.traversal", "Traversal"),
    ("triangle_", "workloads.community", "TriangleCounting"),
    ("leiden_", "workloads.community", "LeidenCommunities"),
    ("clustering_", "workloads.community", "ClusteringCoefficient"),
    ("wcc_", "workloads.community", "WeaklyConnectedComponents"),
    ("community_", "workloads.community", "Community"),
    ("ldbc_", "workloads.ldbc_snb", "LDBC"),
    ("pattern_match_", "workloads.knowledge_graph", "PatternMatch"),
    ("write_throughput_", "workloads.knowledge_graph", "WriteThroughput"),
    ("mixed_workload_", "workloads.knowledge_graph", "MixedWorkload"),
]

# Fixed-name workloads (prefix -> (module, class_name))
_WORKLOAD_FIXED = {
    "facebook_": ("workloads.real_world", "FacebookSocialNetwork"),
    "github_": ("workloads.real_world", "GitHubDevelopers"),
    "scale_free_": ("workloads.real_world", "ScaleFreeNetwork"),
    "small_world_": ("workloads.real_world", "SmallWorldNetwork"),
}

# All workload modules for discovery
_WORKLOAD_MODULES = [
    "workloads.pagerank",
    "workloads.centrality",
    "workloads.community",
    "workloads.traversal",
    "workloads.real_world",
    "workloads.ldbc_snb",
    "workloads.knowledge_graph",
]


def discover_workloads():
    """Discover all workload classes across all modules.

    Returns list of (module_name, class_name, workload_name) tuples.
    """
    results = []
    for mod_path in _WORKLOAD_MODULES:
        try:
            mod = importlib.import_module(mod_path)
        except ImportError:
            continue
        for attr_name in dir(mod):
            obj = getattr(mod, attr_name)
            if isinstance(obj, type) and hasattr(obj, "NAME") and obj.NAME is not None:
                results.append((mod_path, attr_name, obj.NAME))
    return results



def _post_load_error_is_tolerable(exc: Exception) -> bool:
    """The one setup-failure class a re-run may ignore.

    Post-load setup is re-run on every iteration and on --skip-load, so
    the statements must be idempotent.  Most are guarded (IF NOT EXISTS,
    an EXISTS-gated projection drop); PREPARE has no guard and fails on
    the second pass with "prepared statement ... already exists".  That
    is the whole tolerable class.  Anything else -- a failed
    pdb_graph_store_build(), a missing function, a timeout -- means the
    instrument is broken, and a run measured against it is a number
    under an unstated condition.  A bare `except: pass` here would let a
    failed store build go unnoticed for the rest of the run.
    """
    return "already exists" in str(exc).lower()


def _apply_runner_gucs(runner):
    """Apply a runner's database-level bench GUCs, if it has any."""
    apply = getattr(runner, "_apply_bench_gucs", None)
    if apply is not None:
        apply()


def _run_post_load_query(runner, query, params):
    """Run one post-load setup statement; abort the run unless the
    failure is the tolerable idempotency class."""
    run = getattr(runner, "execute_setup_query", runner.execute_query)
    try:
        run(query, params)
    except Exception as exc:
        if _post_load_error_is_tolerable(exc):
            return
        one_line = " ".join(str(query).split())
        raise RuntimeError(
            "post-load setup statement failed; the benchmark cannot run "
            f"against a broken setup.\n  statement: {one_line[:300]}\n"
            f"  error: {exc}"
        ) from exc


class BenchmarkOrchestrator:
    """Main benchmark orchestrator"""

    def __init__(self):
        self._load_result = None
        # Import runners here to avoid circular imports
        from runners.plexaridb import PlexariDBRunner
        from runners.neo4j import Neo4jRunner
        from runners.memgraph import MemgraphRunner
        from runners.plexaridb_bolt import PlexariDBBoltRunner
        from runners.age import AgeRunner

        self.runners = {
            "plexaridb": PlexariDBRunner,
            "plexaridb-bolt": PlexariDBBoltRunner,
            "neo4j": Neo4jRunner,
            "memgraph": MemgraphRunner,
            "age": AgeRunner,
            "tigergraph": None,  # named, but no runner exists for it
        }
        self.results = []

    def load_workload(
        self, workload_name: str, benchmark_context: BenchmarkContext
    ) -> Workload:
        """Dynamically load workload class"""
        try:
            # Check fixed-name workloads first
            for prefix, (mod_path, cls_name) in _WORKLOAD_FIXED.items():
                if workload_name.startswith(prefix):
                    module = importlib.import_module(mod_path)
                    workload_class = getattr(module, cls_name)
                    return workload_class(benchmark_context)

            # Check prefix-based workloads
            for prefix, mod_path, cls_prefix in _WORKLOAD_PREFIXES:
                if workload_name.startswith(prefix):
                    module = importlib.import_module(mod_path)
                    suffix = workload_name[len(prefix) :]
                    class_name = f"{cls_prefix}{_snake_to_pascal(suffix)}"
                    workload_class = getattr(module, class_name)
                    return workload_class(benchmark_context)

            raise ValueError(f"Unknown workload: {workload_name}")

        except (ImportError, AttributeError) as e:
            raise ValueError(f"Failed to load workload '{workload_name}': {e}")

    def parse_query_pattern(self, pattern: str) -> Dict[str, str]:
        """Parse NAME/GROUP/QUERY pattern"""
        parts = pattern.split("/")
        if len(parts) != 3:
            raise ValueError("Pattern must be NAME/GROUP/QUERY (use * for wildcards)")

        return {"name": parts[0], "group": parts[1], "query": parts[2]}

    def run_benchmark(
        self,
        vendor_name: str,
        workload_pattern: str,
        benchmark_context: BenchmarkContext,
        skip_load: bool = False,
    ) -> List[Dict]:
        """Run benchmark for given vendor and workload pattern"""

        # Get runner for vendor
        if vendor_name not in self.runners:
            raise ValueError(
                f"Unknown vendor: {vendor_name}. Available: {list(self.runners.keys())}"
            )

        runner_class = self.runners[vendor_name]
        runner = runner_class(benchmark_context)

        # Parse workload pattern
        pattern = self.parse_query_pattern(workload_pattern)
        workload_name = pattern["name"]

        # Load workload
        workload = self.load_workload(workload_name, benchmark_context)

        # Initialize database and load dataset
        if skip_load:
            sp = Spinner(f"Connecting to {vendor_name}...")
            sp.start()
            runner._ensure_connection() if hasattr(
                runner, "_ensure_connection"
            ) else runner.initialize()
            # The database-level GUCs a runner needs (Bolt cannot SET) are
            # applied in initialize(), which --skip-load bypasses, so they
            # are applied here too: without them the Bolt pass would run
            # Leiden serially against the native pass's parallel workers.
            _apply_runner_gucs(runner)
            sp.stop(f"Connected to {vendor_name} (skip-load)")

            # Re-run post-load setup so projections, PREPARE statements,
            # and per-session caches are populated for the new connection.
            # The post-load queries are written to be re-run: projection
            # drops are guarded with EXISTS, and a PREPARE that already
            # exists is the one tolerated failure
            # (_post_load_error_is_tolerable).  Without this, --skip-load
            # fails pagerank/ic2/ic6/community_detection, because the
            # projection and prepared plans live on the previous connection
            # and don't survive cleanup().
            if hasattr(workload, "post_load_queries"):
                post_queries = workload.post_load_queries()
                if post_queries:
                    sp = Spinner(
                        f"Re-running {len(post_queries)} post-load setup queries..."
                    )
                    sp.start()
                    for query, params in post_queries:
                        _run_post_load_query(runner, query, params)
                    sp.stop("Post-load re-setup complete")
        else:
            sp = Spinner(f"Initializing {vendor_name}...")
            sp.start()
            runner.initialize()
            sp.stop(f"Initialized {vendor_name}")

            dataset_queries = workload.dataset_generator()
            index_queries = workload.indexes_generator()

            if dataset_queries:
                sp = Spinner(
                    f"Loading {len(dataset_queries)} batches into {vendor_name}..."
                )
                sp.start()
                load_start = time.time()
                # Runners with a bulk_load hook get the whole batch at once
                # so they can use COPY (psycopg2) or neo4j-admin import,
                # which skip the per-statement round trip that dominates a
                # per-row load of a million-edge graph. Fall back to
                # per-row for runners that don't implement it.
                if hasattr(runner, "bulk_load") and callable(runner.bulk_load):
                    runner.bulk_load(dataset_queries)
                else:
                    for query, params in dataset_queries:
                        runner.execute_query(query, params)
                load_ms = (time.time() - load_start) * 1000
                sp.stop(f"Loaded {len(dataset_queries)} batches ({load_ms:.0f}ms)")

            # Indexes go AFTER bulk load: (a) one index build over a
            # populated table costs less than maintaining the index on
            # every insert; (b) Neo4j's neo4j-admin import wipes existing indexes
            # via --overwrite-destination, so they must be recreated post-load.
            if index_queries:
                sp = Spinner(f"Creating {len(index_queries)} indexes...")
                sp.start()
                for query, params in index_queries:
                    try:
                        runner.execute_query(query, params)
                    except Exception:
                        # Some indexes may already exist from prior schema
                        # bootstrap; ignore those failures.
                        pass
                sp.stop(f"Created {len(index_queries)} indexes")

                # Record data loading as a benchmark result
                load_result = {
                    "vendor": vendor_name,
                    "workload": workload_name,
                    "query": "data_loading.ingest",
                    "execution_time_ms": load_ms,
                    "timestamp": datetime.now().isoformat(),
                    "query_string": f"{len(dataset_queries)} batch operations",
                    "parameters": {},
                    "result_count": 0,
                }
                # Stash for later — added to results after benchmark queries
                self._load_result = load_result

            if hasattr(workload, "post_load_queries"):
                post_queries = workload.post_load_queries()
                if post_queries:
                    sp = Spinner(
                        f"Running {len(post_queries)} post-load setup queries..."
                    )
                    sp.start()
                    for query, params in post_queries:
                        _run_post_load_query(runner, query, params)
                    sp.stop("Post-load setup complete")

            # Create optimized graph projections for Neo4j after data is loaded
            if vendor_name == "neo4j" and not (
                hasattr(workload, "post_load_queries") and workload.post_load_queries()
            ):
                # Only create default projection if workload didn't provide its own
                try:
                    result = runner.execute_query(
                        "CALL gds.graph.exists('testGraph') YIELD exists", {}
                    )
                    if result and result[0].get("exists", False):
                        print("[OK] Using existing optimized graph projection")
                    else:
                        print("Creating enterprise-grade optimized graph projection...")
                        if hasattr(runner, "create_optimized_graph_projection"):
                            runner.create_optimized_graph_projection("testGraph")
                        else:
                            runner.execute_query(
                                "CALL gds.graph.project('testGraph', 'TestNode', {CONNECTS: {orientation: 'UNDIRECTED'}})",
                                {},
                            )
                except Exception as e:
                    print(f"[WARN] Graph projection warning: {e}")
                    try:
                        runner.execute_query(
                            "CALL gds.graph.project('testGraph', 'TestNode', {CONNECTS: {orientation: 'UNDIRECTED'}})",
                            {},
                        )
                    except Exception as e2:
                        print(f"[FAIL] Projection failed: {e2}")

        # Get benchmark queries
        benchmark_queries = workload.get_benchmark_queries()
        filtered_queries = self.filter_queries(benchmark_queries, pattern)

        if not filtered_queries:
            print(f"[WARN] No queries matched pattern: {workload_pattern}")
            return []

        # Rich progress display
        progress = BenchmarkProgress(vendor_name, workload_name, len(filtered_queries))
        progress.header()

        # Run benchmarks
        results = []
        for query_name, query_method in filtered_queries.items():
            progress.begin_query(query_name)
            try:
                # A workload with a parameter file runs each seeded
                # query once per set (warm-up and samples per set);
                # every other workload has the one implicit set, None.
                param_sets = (workload.parameter_sets(query_name)
                              if hasattr(workload, "parameter_sets") else [None])
                set_runs = []
                for param_set in param_sets:
                    with _activated(workload, param_set):
                        query, params = query_method()
                    set_runs.append(_time_query(
                        runner, query, params, benchmark_context.warm_up, param_set))

                benchmark_result = {
                    "vendor": vendor_name,
                    "workload": workload_name,
                    "query": query_name,
                    "timestamp": datetime.now().isoformat(),
                }
                benchmark_result.update(_aggregate_parameter_runs(
                    set_runs, getattr(workload, "parameter_file", None)))
                execution_time = benchmark_result["execution_time_ms"]

                results.append(benchmark_result)
                progress.update(query_name, execution_time, success=True)

            except Exception as e:
                results.append(
                    {
                        "vendor": vendor_name,
                        "workload": workload_name,
                        "query": query_name,
                        "execution_time_ms": -1,
                        "timestamp": datetime.now().isoformat(),
                        "error": str(e),
                        "result_count": 0,
                    }
                )
                progress.update(query_name, -1, success=False)

        progress.summary()

        # Prepend data loading result if we measured it
        if hasattr(self, "_load_result") and self._load_result:
            results.insert(0, self._load_result)
            self._load_result = None

        # The engine versions measured, for the export's metadata.
        self._engine_info = (runner.engine_info()
                             if hasattr(runner, "engine_info") else {})

        # Cleanup
        runner.cleanup()

        return results

    def filter_queries(
        self, queries: Dict[str, callable], pattern: Dict[str, str]
    ) -> Dict[str, callable]:
        """Filter queries based on pattern (supporting wildcards)"""
        filtered = {}

        for query_full_name, query_method in queries.items():
            # Parse group.query format
            if "." in query_full_name:
                group, query = query_full_name.split(".", 1)
            else:
                group, query = "default", query_full_name

            # Check if matches pattern
            if (pattern["group"] == "*" or pattern["group"] == group) and (
                pattern["query"] == "*" or pattern["query"] == query
            ):
                filtered[query_full_name] = query_method

        return filtered


def list_workloads():
    """List all available workloads grouped by module."""
    workloads = discover_workloads()
    if not workloads:
        print("No workloads found.")
        return

    by_module = {}
    for mod_path, cls_name, wk_name in workloads:
        by_module.setdefault(mod_path, []).append((cls_name, wk_name))

    print("Available workloads:")
    print("====================")
    for mod_path in sorted(by_module):
        short_name = mod_path.rsplit(".", 1)[-1]
        print(f"\n  {short_name}:")
        for cls_name, wk_name in sorted(by_module[mod_path], key=lambda x: x[1]):
            print(f"    {wk_name:<30s} ({cls_name})")
    print(f"\nTotal: {len(workloads)} workloads")
    print("\nUsage: benchmark.py <vendor> --workload <name>")
    print("       benchmark.py <vendor> --workload all")


def _activated(workload, param_set):
    """The workload's activate() when it has one; a no-op otherwise."""
    if hasattr(workload, "activate"):
        return workload.activate(param_set)
    return contextlib.nullcontext()


# Measure N iterations and report the median.  A single timing of a
# small query varies with cache warmth by more than the changes a run
# is meant to show; the median over several hot iterations is stable.
MEASURE_ITERS = 5


def _time_query(runner, query, params, warm_up, param_set=None):
    """Warm up, then take MEASURE_ITERS samples of one query text."""
    if warm_up != "cold":
        for _ in range(3 if warm_up == "hot" else 10):
            try:
                runner.execute_query(query, params)
            except Exception:
                break
    samples_ms = []
    last_result = None
    for _ in range(MEASURE_ITERS):
        start_time = time.time()
        last_result = runner.execute_query(query, params)
        end_time = time.time()
        samples_ms.append((end_time - start_time) * 1000)
    samples_ms.sort()
    return {
        "param_set": param_set,
        "query": query,
        "params": params,
        "samples_ms": samples_ms,
        "median_ms": samples_ms[len(samples_ms) // 2],
        "result_count": len(last_result) if last_result else 0,
    }


def _aggregate_parameter_runs(set_runs, parameter_file=None):
    """Fold the per-set timings into one result record.

    One implicit set keeps the record shape every consumer reads:
    ``execution_time_ms`` (the median), ``execution_time_samples_ms``
    (sorted), ``query_string``, ``parameters``, ``result_count``.  With a
    parameter file the query time is the median over every set's
    samples, the samples are all of them, and ``parameter_sets`` keeps
    each set's label, Person, degree, samples, median and row count so
    the per-seed distribution stays in the artifact.
    """
    if not set_runs:
        raise ValueError("no parameter sets ran")
    single = len(set_runs) == 1 and set_runs[0]["param_set"] is None
    if single:
        run = set_runs[0]
        return {
            "execution_time_ms": run["median_ms"],
            "execution_time_samples_ms": run["samples_ms"],
            "query_string": run["query"],
            "parameters": run["params"],
            "result_count": run["result_count"],
        }
    samples = sorted(ms for run in set_runs for ms in run["samples_ms"])
    return {
        "execution_time_ms": samples[len(samples) // 2],
        "execution_time_samples_ms": samples,
        "query_string": set_runs[0]["query"],
        "parameters": {
            "parameter_file": os.path.basename(parameter_file) if parameter_file else None,
            "sets": len(set_runs),
        },
        "result_count": sum(run["result_count"] for run in set_runs),
        "parameter_sets": [
            {
                "label": run["param_set"].get("label"),
                "person_id": run["param_set"].get("person_id"),
                "knows_degree": run["param_set"].get("knows_degree"),
                "samples_ms": run["samples_ms"],
                "median_ms": run["median_ms"],
                "result_count": run["result_count"],
                "query_string": run["query"],
            }
            for run in set_runs
        ],
    }


def _export_results(filepath, vendor, pattern_str, benchmark_context, results,
                    engine_info=None):
    """Write results JSON to file.

    Paths in the record are relative to the repository root when they lie
    under it, so a record names no checkout location.
    """
    context = dict(vars(benchmark_context))
    if context.get("export_results"):
        context["export_results"] = _repo_relative(context["export_results"])
    with open(filepath, "w") as f:
        json.dump(
            {
                "metadata": {
                    "vendor": vendor,
                    "pattern": pattern_str,
                    "timestamp": datetime.now().isoformat(),
                    "benchmark_context": context,
                    "engine": engine_info or {},
                },
                "results": results,
            },
            f,
            indent=2,
        )
    print(f"Results exported to: {_repo_relative(filepath)}")


def _repo_relative(path):
    """path relative to the repository root, or unchanged outside it."""
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    full = os.path.abspath(path)
    return os.path.relpath(full, root) if full.startswith(root + os.sep) else path


def main():
    parser = argparse.ArgumentParser(
        description="PlexariDB Benchmark Framework",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  %(prog)s plexaridb --workload pagerank_small
  %(prog)s plexaridb --workload pattern_match_small
  %(prog)s plexaridb --workload all
  %(prog)s neo4j --workload ldbc_snb --warm-up hot
  %(prog)s plexaridb --workload pagerank_small --export results.json
  %(prog)s --list
""",
    )
    parser.add_argument(
        "vendor",
        nargs="?",
        choices=["plexaridb", "plexaridb-bolt", "neo4j", "memgraph", "age"],
        help="Database to benchmark",
    )
    parser.add_argument(
        "--workload",
        "-w",
        help="Workload to run (e.g. pagerank_small, ldbc_snb, pattern_match_small, all)",
    )
    parser.add_argument(
        "--list",
        "-l",
        action="store_true",
        help="List available workloads",
    )
    parser.add_argument(
        "--export",
        "-o",
        help="Export results to JSON file",
    )
    parser.add_argument(
        "--warm-up",
        choices=["cold", "hot", "vulcanic"],
        default="cold",
        help="Warm-up strategy (default: cold)",
    )
    parser.add_argument(
        "--skip-load",
        action="store_true",
        help="Reuse data from previous run",
    )
    # Legacy positional args (hidden, for backwards compat)
    parser.add_argument("command", nargs="?", help=argparse.SUPPRESS)
    parser.add_argument("pattern", nargs="?", help=argparse.SUPPRESS)
    # Legacy named args
    parser.add_argument("--export-results", help=argparse.SUPPRESS)
    parser.add_argument(
        "--single-threaded-runtime-sec", type=int, default=10, help=argparse.SUPPRESS
    )
    parser.add_argument(
        "--num-workers-for-benchmark", type=int, default=1, help=argparse.SUPPRESS
    )
    parser.add_argument(
        "--no-authorization", action="store_true", help=argparse.SUPPRESS
    )

    args = parser.parse_args()

    # Handle --list
    if args.list:
        list_workloads()
        return

    # Resolve workload: new --workload flag takes priority, fall back to legacy pattern
    workload_name = args.workload
    export_path = args.export or args.export_results

    if not workload_name and args.pattern:
        # Legacy mode: benchmark.py plexaridb benchmarks "pagerank_small/*/*"
        workload_name = args.pattern.split("/")[0]

    if not args.vendor or not workload_name:
        parser.print_help()
        print("\nError: vendor and --workload are required (or use --list)")
        sys.exit(1)

    # Build the pattern string
    pattern_str = f"{workload_name}/*/*"

    # Create benchmark context
    benchmark_context = BenchmarkContext(
        vendor_name=args.vendor,
        single_threaded_runtime_sec=args.single_threaded_runtime_sec,
        num_workers=args.num_workers_for_benchmark,
        warm_up=args.warm_up,
        export_results=export_path,
    )

    orchestrator = BenchmarkOrchestrator()

    # Handle "all" workload
    if workload_name == "all":
        all_workloads = discover_workloads()
        if not all_workloads:
            print("No workloads found.")
            sys.exit(1)

        all_results = []
        failed = []
        for mod_path, cls_name, wk_name in sorted(all_workloads, key=lambda x: x[2]):
            try:
                results = orchestrator.run_benchmark(
                    args.vendor,
                    f"{wk_name}/*/*",
                    benchmark_context,
                    skip_load=args.skip_load,
                )
                all_results.extend(results)
            except Exception as e:
                print(f"FAILED: {wk_name}: {e}")
                failed.append(wk_name)

        print_vendor_summary(args.vendor, all_results)

        if export_path:
            _export_results(
                export_path, args.vendor, "all/*/*", benchmark_context, all_results
            )

        if failed:
            sys.exit(1)
        return

    # Single workload
    try:
        results = orchestrator.run_benchmark(
            args.vendor, pattern_str, benchmark_context, skip_load=args.skip_load
        )
        print_vendor_summary(args.vendor, results)

        if export_path:
            _export_results(
                export_path, args.vendor, pattern_str, benchmark_context, results,
                engine_info=getattr(orchestrator, "_engine_info", None),
            )

    except Exception as e:
        print(f"Benchmark failed: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
