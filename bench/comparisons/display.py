# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Rich CLI display for benchmark results.

Provides colored tables, bar charts, and live progress
without any external dependencies (pure ANSI escape codes).
"""

import os
import sys
import time
from typing import Dict, List, Any, Optional

# ANSI color codes
_COLORS = os.environ.get("NO_COLOR") is None and sys.stdout.isatty()


def _c(code: str, text: str) -> str:
    return f"\033[{code}m{text}\033[0m" if _COLORS else text


def bold(t: str) -> str:
    return _c("1", t)


def dim(t: str) -> str:
    return _c("2", t)


def green(t: str) -> str:
    return _c("32", t)


def red(t: str) -> str:
    return _c("31", t)


def yellow(t: str) -> str:
    return _c("33", t)


def cyan(t: str) -> str:
    return _c("36", t)


def magenta(t: str) -> str:
    return _c("35", t)


def white(t: str) -> str:
    return _c("37", t)


def bg_green(t: str) -> str:
    return _c("42;30", t)


def bg_red(t: str) -> str:
    return _c("41;37", t)


def bg_yellow(t: str) -> str:
    return _c("43;30", t)


# ---------------------------------------------------------------------------
# Progress display
# ---------------------------------------------------------------------------


class Spinner:
    """Inline spinner for long-running operations."""

    _FRAMES = (
        ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
        if _COLORS
        else ["|", "/", "-", "\\"]
    )

    def __init__(self, message: str):
        self.message = message
        self._stop = False
        self._thread: Optional[Any] = None
        self._start_time = time.time()

    def start(self):
        import threading

        self._stop = False
        self._start_time = time.time()
        self._thread = threading.Thread(target=self._spin, daemon=True)
        self._thread.start()

    def _spin(self):
        import itertools

        for frame in itertools.cycle(self._FRAMES):
            if self._stop:
                break
            elapsed = time.time() - self._start_time
            line = f"\r  {cyan(frame)} {self.message} {dim(f'({elapsed:.0f}s)')}"
            sys.stdout.write(line)
            sys.stdout.flush()
            time.sleep(0.1)

    def stop(self, final_message: str = ""):
        self._stop = True
        if self._thread:
            self._thread.join(timeout=0.5)
        elapsed = time.time() - self._start_time
        # Clear the spinner line
        sys.stdout.write(
            f"\r  {green('*')} {final_message or self.message} {dim(f'({elapsed:.1f}s)')}\033[K\n"
        )
        sys.stdout.flush()


class BenchmarkProgress:
    """Live progress display for benchmark execution."""

    def __init__(self, vendor: str, workload: str, total_queries: int):
        self.vendor = vendor
        self.workload = workload
        self.total = total_queries
        self.completed = 0
        self.results: List[Dict] = []
        self._start = time.time()

    def header(self):
        print()
        print(bold(f"  {self.vendor}") + dim(f" / {self.workload}"))
        print(dim("  " + "-" * 60))

    def start_phase(self, phase: str) -> Spinner:
        """Start a spinner for a long-running phase (data loading, warm-up, etc.)."""
        spinner = Spinner(phase)
        spinner.start()
        return spinner

    def begin_query(self, query_name: str):
        """Show that a query is running (in-place update)."""
        if not _COLORS:
            return
        bar = _progress_bar(self.completed, self.total, width=20)
        name = query_name[:40].ljust(40)
        counter = dim(f"[{self.completed + 1}/{self.total}]")
        sys.stdout.write(f"\r  {bar} {counter} {name} {dim('running...')}")
        sys.stdout.flush()

    def update(self, query_name: str, time_ms: float, success: bool = True):
        self.completed += 1
        bar = _progress_bar(self.completed, self.total, width=20)

        if success:
            status = green(f"{time_ms:>8.2f}ms")
        else:
            status = red("   FAILED")

        # Truncate query name to fit
        name = query_name[:40].ljust(40)
        counter = dim(f"[{self.completed}/{self.total}]")

        # Clear in-place line and print final result
        if _COLORS:
            sys.stdout.write(f"\r  {bar} {counter} {name} {status}\033[K\n")
            sys.stdout.flush()
        else:
            print(f"  {bar} {counter} {name} {status}")

        self.results.append(
            {
                "query": query_name,
                "time_ms": time_ms,
                "success": success,
            }
        )

    def summary(self):
        elapsed = time.time() - self._start
        passed = sum(1 for r in self.results if r["success"])
        times = [
            r["time_ms"] for r in self.results if r["success"] and r["time_ms"] > 0
        ]

        print(dim("  " + "-" * 60))
        parts = [
            f"  {bold(str(passed))}/{self.total} passed",
        ]
        if times:
            total = sum(times)
            avg = total / len(times)
            fastest = min(times)
            slowest = max(times)
            parts.append(f"total {cyan(f'{total:.0f}ms')}")
            parts.append(f"avg {cyan(f'{avg:.1f}ms')}")
            parts.append(
                f"range {green(f'{fastest:.1f}')}-{yellow(f'{slowest:.1f}')}ms"
            )
        parts.append(dim(f"({elapsed:.1f}s wall)"))
        print("  ".join(parts))
        print()


def _progress_bar(current: int, total: int, width: int = 20) -> str:
    if total == 0:
        return dim("[" + " " * width + "]")
    filled = int(width * current / total)
    bar = green("█" * filled) + dim("░" * (width - filled))
    return f"[{bar}]"


# ---------------------------------------------------------------------------
# Comparison table
# ---------------------------------------------------------------------------


def print_comparison_table(results_by_vendor: Dict[str, List[Dict]]):
    """Print a rich comparison table with speedup bars."""
    if len(results_by_vendor) < 2:
        print("Need at least 2 vendors to compare.")
        return

    vendors = list(results_by_vendor.keys())
    primary = vendors[0]

    # Group by query
    queries = {}
    for vendor, results in results_by_vendor.items():
        for r in results:
            key = r.get("query", "unknown")
            if key not in queries:
                queries[key] = {}
            queries[key][vendor] = r.get("execution_time_ms", -1)

    # Header
    print()
    print(bold("  BENCHMARK COMPARISON"))
    print(dim("  " + "=" * 78))
    print()

    # Column headers
    hdr = f"  {'Query':<35s}"
    for v in vendors:
        hdr += f"  {bold(v):>14s}"
    hdr += f"  {'Speedup':>12s}  {'':>20s}"
    print(hdr)
    print(dim("  " + "-" * 78))

    speedups = []

    for query_name in sorted(queries.keys()):
        times = queries[query_name]
        name = query_name[:34].ljust(35)

        row = f"  {name}"
        for v in vendors:
            t = times.get(v, -1)
            if t < 0:
                row += f"  {'N/A':>10s}"
            else:
                row += f"  {t:>10.2f}ms"

        # Speedup calculation (primary vs first competitor)
        t_primary = times.get(primary, -1)
        t_other = times.get(vendors[1], -1)
        speedup_str = ""
        bar_str = ""

        if t_primary > 0 and t_other > 0:
            factor = t_other / t_primary
            speedups.append(factor)

            if factor >= 1.5:
                speedup_str = green(f"{factor:>5.1f}x")
                bar_str = _speedup_bar(factor, primary)
            elif factor >= 1.0:
                speedup_str = cyan(f"{factor:>5.1f}x")
                bar_str = _speedup_bar(factor, primary)
            elif factor >= 0.67:
                speedup_str = yellow(f"{factor:>5.1f}x")
                bar_str = _speedup_bar(factor, primary)
            else:
                speedup_str = red(f"{factor:>5.1f}x")
                bar_str = _speedup_bar(factor, primary)

        row += f"  {speedup_str:>12s}  {bar_str}"
        print(row)

    # Summary
    print(dim("  " + "-" * 78))
    if speedups:
        avg = sum(speedups) / len(speedups)
        wins = sum(1 for s in speedups if s > 1.0)
        losses = sum(1 for s in speedups if s < 1.0)
        ties = len(speedups) - wins - losses

        print()
        print(bold("  SUMMARY"))
        print(f"  Average speedup:  {_color_factor(avg)}")
        print(f"  Best speedup:     {_color_factor(max(speedups))}")
        print(f"  Worst speedup:    {_color_factor(min(speedups))}")
        print(
            f"  Record:           {green(str(wins))} wins  "
            f"{red(str(losses))} losses  "
            f"{dim(str(ties))} ties  "
            f"({len(speedups)} queries)"
        )

        if avg > 1.0:
            winner = primary
        else:
            winner = vendors[1]
            avg = 1.0 / avg
        print()
        print(f"  {bg_green(f' {winner} wins with {avg:.1f}x average speedup ')}")
    print()


def _speedup_bar(factor: float, winner_name: str, width: int = 20) -> str:
    """Render a horizontal bar showing speedup magnitude."""
    # Normalize: 1x = half bar, 10x = full bar
    import math

    log_factor = math.log2(max(factor, 0.1))  # -3.3 to ~3.3 for 0.1x to 10x
    normalized = (log_factor + 3.3) / 6.6  # 0.0 to 1.0
    normalized = max(0.0, min(1.0, normalized))

    filled = int(width * normalized)
    mid = width // 2

    bar_chars = []
    for i in range(width):
        if i < filled and i < mid:
            bar_chars.append(red("▓"))
        elif i < filled:
            bar_chars.append(green("▓"))
        elif i == mid:
            bar_chars.append(dim("│"))
        else:
            bar_chars.append(dim("░"))

    return "".join(bar_chars)


def _color_factor(factor: float) -> str:
    if factor >= 2.0:
        return bold(green(f"{factor:.1f}x"))
    elif factor >= 1.0:
        return green(f"{factor:.1f}x")
    elif factor >= 0.5:
        return yellow(f"{factor:.1f}x")
    else:
        return red(f"{factor:.1f}x")


# ---------------------------------------------------------------------------
# Single-vendor summary
# ---------------------------------------------------------------------------


def print_vendor_summary(vendor: str, results: List[Dict]):
    """Print a summary table for a single vendor run."""
    if not results:
        print(f"  No results for {vendor}.")
        return

    times = [
        r["execution_time_ms"] for r in results if r.get("execution_time_ms", -1) > 0
    ]
    failed = [r for r in results if r.get("execution_time_ms", -1) <= 0]

    print()
    print(bold(f"  {vendor.upper()} RESULTS"))
    print(dim("  " + "=" * 60))
    print()

    # Results table
    print(f"  {'Query':<40s}  {'Time':>10s}  {'Rows':>6s}")
    print(dim("  " + "-" * 60))

    for r in sorted(results, key=lambda x: x.get("execution_time_ms", 999999)):
        name = r.get("query", "?")[:39].ljust(40)
        t = r.get("execution_time_ms", -1)
        rows = r.get("result_count", 0)

        if t < 0:
            time_str = red("FAILED")
        elif t < 10:
            time_str = green(f"{t:>7.2f}ms")
        elif t < 100:
            time_str = cyan(f"{t:>7.2f}ms")
        elif t < 1000:
            time_str = yellow(f"{t:>7.2f}ms")
        else:
            time_str = red(f"{t:>7.0f}ms")

        print(f"  {name}  {time_str}  {rows:>6d}")

    # Footer
    print(dim("  " + "-" * 60))
    if times:
        total = sum(times)
        avg = total / len(times)
        print(
            f"  Total: {cyan(f'{total:.0f}ms')}  "
            f"Avg: {cyan(f'{avg:.1f}ms')}  "
            f"Queries: {bold(str(len(results)))}  "
            f"Failed: {red(str(len(failed))) if failed else green('0')}"
        )
    print()
