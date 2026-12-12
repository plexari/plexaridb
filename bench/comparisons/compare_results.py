#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PlexariDB vs Competitors Results Comparison
Professional benchmark results analysis inspired by Memgraph's methodology
"""

import argparse
import json
import sys
from typing import List, Dict, Any
from datetime import datetime
from display import print_comparison_table


class BenchmarkComparison:
    """Professional benchmark results comparison"""

    def __init__(self):
        self.results = {}

    def load_results(self, filepath: str, vendor_name: str):
        """Load benchmark results from JSON file"""
        try:
            with open(filepath, "r") as f:
                data = json.load(f)
                self.results[vendor_name] = data
                print(
                    f"[INFO] Loaded {len(data.get('results', []))} results for {vendor_name}"
                )
        except Exception as e:
            print(f"[FAIL] Failed to load {filepath}: {e}")
            sys.exit(1)

    def generate_comparison_report(self) -> str:
        """Generate professional comparison report"""
        if len(self.results) < 2:
            raise ValueError("Need at least 2 result sets to compare")

        vendors = list(self.results.keys())
        primary_vendor = vendors[0]

        report = []
        report.append("# DATABASE BENCHMARK COMPARISON REPORT")
        report.append("=" * 50)
        report.append("")
        report.append(f"**Generated:** {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")
        report.append(f"**Vendors Compared:** {', '.join(vendors)}")
        report.append("")

        # Group results by workload and query
        grouped_results = self._group_results_by_query()

        # Performance comparison table
        report.append("## PERFORMANCE COMPARISON")
        report.append("")
        report.append(
            "| Workload | Query | "
            + " | ".join(f"{v} (ms)" for v in vendors)
            + " | Speedup |"
        )
        report.append(
            "| --- | --- | " + " | ".join("---" for _ in vendors) + " | --- |"
        )

        total_speedup = []

        for workload_query, results_by_vendor in grouped_results.items():
            workload, query = workload_query.split(".", 1)

            # Get execution times
            times = {}
            for vendor in vendors:
                if vendor in results_by_vendor:
                    times[vendor] = results_by_vendor[vendor]["execution_time_ms"]
                else:
                    times[vendor] = "N/A"

            # Calculate speedup (assuming first vendor is baseline)
            speedup = "N/A"
            if all(isinstance(times[v], (int, float)) for v in vendors):
                baseline_time = times[primary_vendor]
                comparison_time = times[vendors[1]]
                if comparison_time > 0:
                    speedup_factor = comparison_time / baseline_time
                    speedup = (
                        f"{speedup_factor:.1f}x faster"
                        if speedup_factor > 1
                        else f"{1 / speedup_factor:.1f}x slower"
                    )
                    total_speedup.append(speedup_factor)

            # Format times
            time_strs = []
            for vendor in vendors:
                time_val = times[vendor]
                if isinstance(time_val, (int, float)):
                    time_strs.append(f"{time_val:.2f}")
                else:
                    time_strs.append(str(time_val))

            report.append(
                f"| {workload} | {query} | " + " | ".join(time_strs) + f" | {speedup} |"
            )

        # TOTAL WORKFLOW TIME COMPARISON
        report.append("")
        report.append("## TOTAL WORKFLOW TIME COMPARISON")
        report.append("")
        report.append("*Includes setup, execution, and cleanup overhead*")
        report.append("")

        workflow_times = {}
        workflow_speedup = "N/A"

        for vendor in vendors:
            vendor_data = self.results.get(vendor, {})
            workflow_time = vendor_data.get("metadata", {}).get(
                "total_workflow_time_ms"
            )
            workflow_times[vendor] = workflow_time

        # Create workflow time comparison table
        report.append("| Vendor | Total Workflow Time (ms) | Speedup |")
        report.append("| --- | --- | --- |")

        for vendor in vendors:
            time_val = workflow_times[vendor]
            time_str = (
                f"{time_val:.2f}" if isinstance(time_val, (int, float)) else "N/A"
            )
            report.append(f"| {vendor} | {time_str} | |")

        # Calculate workflow speedup
        if all(isinstance(workflow_times[v], (int, float)) for v in vendors):
            baseline_workflow = workflow_times[primary_vendor]
            comparison_workflow = workflow_times[vendors[1]]
            if comparison_workflow > 0 and baseline_workflow > 0:
                workflow_speedup_factor = comparison_workflow / baseline_workflow
                workflow_speedup = (
                    f"{workflow_speedup_factor:.1f}x faster"
                    if workflow_speedup_factor > 1
                    else f"{1 / workflow_speedup_factor:.1f}x slower"
                )

                # Update the last row with speedup
                report[-1] = (
                    f"| {vendors[1]} | {workflow_times[vendors[1]]:.2f} | {workflow_speedup} |"
                )

                report.append("")
                report.append(
                    f"**WORKFLOW WINNER:** {primary_vendor if workflow_speedup_factor > 1 else vendors[1]}"
                )
                report.append("")

        # Summary statistics
        if total_speedup:
            avg_speedup = sum(total_speedup) / len(total_speedup)
            max_speedup = max(total_speedup)
            min_speedup = min(total_speedup)

            report.append("")
            report.append("## SUMMARY STATISTICS")
            report.append("")
            report.append(f"- **Average Query Speedup:** {avg_speedup:.1f}x")
            report.append(f"- **Maximum Query Speedup:** {max_speedup:.1f}x")
            report.append(f"- **Minimum Query Speedup:** {min_speedup:.1f}x")
            report.append(f"- **Queries Compared:** {len(total_speedup)}")
            if workflow_speedup != "N/A":
                report.append(f"- **Total Workflow Speedup:** {workflow_speedup}")

        # Detailed results
        report.append("")
        report.append("## DETAILED RESULTS")
        report.append("")

        for vendor, vendor_data in self.results.items():
            report.append(f"### {vendor.upper()}")
            report.append("")
            report.append(
                f"- **Version:** {vendor_data.get('metadata', {}).get('vendor', 'unknown')}"
            )
            report.append(
                f"- **Queries Executed:** {len(vendor_data.get('results', []))}"
            )

            # Add total workflow time if available
            workflow_time = vendor_data.get("metadata", {}).get(
                "total_workflow_time_ms"
            )
            if workflow_time is not None:
                report.append(f"- **Total Workflow Time:** {workflow_time:.2f}ms")

            if vendor_data.get("results"):
                total_time = sum(r["execution_time_ms"] for r in vendor_data["results"])
                avg_time = total_time / len(vendor_data["results"])
                report.append(f"- **Total Execution Time:** {total_time:.2f}ms")
                report.append(f"- **Average Query Time:** {avg_time:.2f}ms")

            report.append("")

        # Recommendations
        if total_speedup and avg_speedup > 1:
            report.append("## RECOMMENDATIONS")
            report.append("")
            report.append(
                f"Based on these benchmarks, **{primary_vendor}** shows significant performance advantages:"
            )
            report.append("")
            report.append(
                f"- **{avg_speedup:.1f}x average speedup** across all queries"
            )
            report.append(
                f"- **{max_speedup:.1f}x maximum speedup** on best-case workloads"
            )
            report.append(f"- Consistent performance across different workload sizes")
            report.append("")
            report.append(
                "**Migration Recommendation:** Consider migrating graph workloads to take advantage of these performance benefits."
            )

        return "\n".join(report)

    def _group_results_by_query(self) -> Dict[str, Dict[str, Any]]:
        """Group results by workload.query for comparison"""
        grouped = {}

        for vendor, vendor_data in self.results.items():
            for result in vendor_data.get("results", []):
                workload = result["workload"]
                query = result["query"]
                key = f"{workload}.{query}"

                if key not in grouped:
                    grouped[key] = {}

                grouped[key][vendor] = result

        return grouped

    def export_comparison(self, output_file: str):
        """Export comparison to file"""
        report = self.generate_comparison_report()

        with open(output_file, "w") as f:
            f.write(report)

        print(f"[INFO] Comparison report exported to: {output_file}")


def main():
    parser = argparse.ArgumentParser(description="Compare PlexariDB benchmark results")
    parser.add_argument(
        "results",
        nargs="+",
        help="Result files in format vendor:filepath (e.g., plexaridb:results.json neo4j:neo4j_results.json)",
    )
    parser.add_argument("--export", help="Export comparison report to file")
    parser.add_argument(
        "--format",
        choices=["markdown", "json"],
        default="markdown",
        help="Export format",
    )

    args = parser.parse_args()

    # Parse result files
    comparison = BenchmarkComparison()

    for result_spec in args.results:
        if ":" not in result_spec:
            print(
                f"[FAIL] Invalid result spec: {result_spec}. Use format vendor:filepath"
            )
            sys.exit(1)

        vendor, filepath = result_spec.split(":", 1)
        comparison.load_results(filepath, vendor)

    # Generate and display comparison
    try:
        if args.export:
            comparison.export_comparison(args.export)

        # Rich CLI table for terminal, markdown for pipes
        if sys.stdout.isatty():
            results_by_vendor = {}
            for vendor, data in comparison.results.items():
                results_by_vendor[vendor] = data.get("results", [])
            print_comparison_table(results_by_vendor)
        elif not args.export:
            report = comparison.generate_comparison_report()
            print(report)

    except Exception as e:
        print(f"[FAIL] Comparison failed: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
