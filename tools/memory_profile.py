#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
memory_profile — track PG backend RSS while running a Cypher workload.

Catches the class of memory leaks that unit tests miss: per-query
allocations that aren't released to the OS until the backend exits.
Symptom is RSS growing over thousands of identical queries.  Cause is
usually a memory-context leak — palloc into a longer-lived context than
intended (often CurrentMemoryContext when the path forgot to switch).

How it works:
  1. Open a single libpq connection (one backend pid for the whole run).
  2. Run `SELECT pg_backend_pid()` once to find the backend pid.
  3. Loop N times: run the workload query, sample `/proc/<pid>/status`
     VmRSS every K iterations.
  4. Report RSS over time, plus a slope in KB per query from a linear
     fit across the second half of the samples (the first half is
     warmup).

The slope is the summary.  Zero or near zero is healthy.  A consistent
positive slope across several runs is a leak.

Security framing
----------------
- A real memory leak in the per-query path is a DoS amplifier: a single
  authenticated user can OOM a backend with N queries.
- A leak in a *parser* path (where allocation size is attacker-controlled)
  is worse: it lets a low-rate attacker exhaust memory faster than
  rate-limiting catches.
- A fuzzer can report growth that comes from its own harness rather than
  the extension.  This tool checks the extension under a realistic,
  repeated workload instead of a fuzzer's pathological inputs.

Usage:
    # Default: 5000 iterations of a parser-heavy query
    python3 tools/memory_profile.py

    # Custom workload
    python3 tools/memory_profile.py --query "MATCH (n) RETURN count(n)"

    # Quick smoke
    python3 tools/memory_profile.py --iterations 500

Output: a human-readable summary on stdout and, with --json-out, a JSON
file with the full sample series for further analysis.  Exit status 0 on
PASS, 1 on FAIL or too few samples, 2 or 3 when the connection or a
query fails.

Dependencies: stdlib only.  Talks to PG via docker exec + psql (same
pattern as cypher_smith.py).  No psycopg dependency.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
import time
from typing import Optional


# Default workload: a Cypher query that exercises parser + planner + executor.
# Chosen because it's parser-heavy (good leak surface) but cheap to run.
DEFAULT_QUERY = (
    "RETURN [x IN range(1, 10) | x * 2] AS doubled, "
    "size([1, 2, 3, 4, 5]) AS sz"
)


def psql(container: str, db: str, sql: str, timeout: int = 10) -> tuple[int, str, str]:
    cmd = [
        "docker", "exec", "-i", container,
        "psql", "-U", "postgres", "-d", db,
        "-A", "-t", "-c", sql,
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    return proc.returncode, proc.stdout.strip(), proc.stderr.strip()


class PersistentPsql:
    """A single long-lived psql process for the duration of the run.

    This is what lets us track a SINGLE backend pid's RSS across N
    queries, which is the only way to catch per-query leaks.  Each
    `psql -c "..."` opens a new backend, so RSS tracking against
    one-shot psql is meaningless.

    Interactive mode: pipe SQL on stdin, parse output from stdout.
    Uses a unique sentinel after each query to know when output is
    complete.
    """

    SENTINEL = "__MEMPROF_DONE__"

    def __init__(self, container: str, db: str) -> None:
        self.proc = subprocess.Popen(
            ["docker", "exec", "-i", container, "psql",
             "-U", "postgres", "-d", db, "-A", "-t", "-q"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
        )
        assert self.proc.stdin is not None and self.proc.stdout is not None

    def query(self, sql: str) -> tuple[bool, str]:
        """Run SQL, return (ok, output).  Blocks until the sentinel arrives."""
        assert self.proc.stdin is not None and self.proc.stdout is not None
        # Use \echo to emit the sentinel after the SQL completes.
        self.proc.stdin.write(sql.rstrip(";") + ";\n")
        self.proc.stdin.write(f"\\echo {self.SENTINEL}\n")
        self.proc.stdin.flush()

        out_lines: list[str] = []
        ok = True
        while True:
            line = self.proc.stdout.readline()
            if not line:
                ok = False
                break
            line = line.rstrip("\n")
            if line == self.SENTINEL:
                break
            if line.startswith("ERROR:"):
                ok = False
            out_lines.append(line)
        return ok, "\n".join(out_lines)

    def close(self) -> None:
        if self.proc.stdin is not None:
            try:
                self.proc.stdin.write("\\q\n")
                self.proc.stdin.flush()
            except (BrokenPipeError, OSError):
                pass
        self.proc.terminate()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()


def get_backend_pid(persistent: PersistentPsql) -> Optional[int]:
    """Get the backend pid of the persistent connection."""
    ok, out = persistent.query("SELECT pg_backend_pid()")
    if not ok:
        print(f"failed to get backend pid: {out}", file=sys.stderr)
        return None
    out = out.strip()
    try:
        return int(out)
    except ValueError:
        print(f"unparsable pid output: {out!r}", file=sys.stderr)
        return None


def read_rss_kb(container: str, pid: int) -> Optional[int]:
    """Read VmRSS (KB) for the backend pid from /proc/<pid>/status."""
    cmd = ["docker", "exec", container, "cat", f"/proc/{pid}/status"]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
    if proc.returncode != 0:
        return None
    for line in proc.stdout.splitlines():
        if line.startswith("VmRSS:"):
            # "VmRSS:    NNNN kB"
            return int(line.split()[1])
    return None


def linear_slope(xs: list[int], ys: list[int]) -> float:
    """Least-squares slope of ys vs xs (no numpy)."""
    if len(xs) < 2:
        return 0.0
    n = len(xs)
    mx = sum(xs) / n
    my = sum(ys) / n
    num = sum((xs[i] - mx) * (ys[i] - my) for i in range(n))
    den = sum((xs[i] - mx) ** 2 for i in range(n))
    return num / den if den != 0 else 0.0


def main() -> int:
    parser = argparse.ArgumentParser(description="PG backend memory profile")
    parser.add_argument("--container", default=pdb_env.container())
    parser.add_argument("--db", default=os.environ.get("PLEXARIDB_DB", "plexaridb"))
    parser.add_argument("--query", default=DEFAULT_QUERY)
    parser.add_argument("--iterations", type=int, default=5000)
    parser.add_argument("--sample-every", type=int, default=100,
                        help="Sample RSS every N iterations")
    parser.add_argument("--threshold-kb-per-query", type=float, default=0.5,
                        help="Slope above this is a fail; default 0.5 KB/query "
                        "(very conservative — real leaks are usually 10+).")
    parser.add_argument("--json-out", help="Write full sample series to this file")
    args = parser.parse_args()

    # Open one long-lived backend.  This is essential: per-query leaks
    # only show up when the same backend stays alive across iterations.
    # A one-shot `psql -c` opens a new backend each time, and memory the
    # OS reclaims at exit would hide the leak.  The one-shot call below
    # only checks that a connection works.

    rc, out, err = psql(args.container, args.db, "SELECT 1")
    if rc != 0:
        print(f"smoke connection failed: {err}", file=sys.stderr)
        return 2

    persistent = PersistentPsql(args.container, args.db)
    pid = get_backend_pid(persistent)
    if pid is None:
        persistent.close()
        return 2

    print(f"workload: {args.query}")
    print(f"backend pid: {pid}")
    print(f"iterations: {args.iterations}, sample every {args.sample_every}")
    print()

    iters: list[int] = []
    rss_kb: list[int] = []
    start = time.monotonic()

    # psql takes SQL, so the Cypher query goes in as a pdb_cypher() call.
    cypher_escaped = args.query.replace("'", "''")
    workload_sql = f"SELECT pdb_cypher('{cypher_escaped}')"

    for i in range(args.iterations):
        ok, out = persistent.query(workload_sql)
        if not ok:
            print(f"query failed at iter {i}: {out}", file=sys.stderr)
            persistent.close()
            return 3

        if i % args.sample_every == 0:
            rss = read_rss_kb(args.container, pid)
            if rss is None:
                print(f"rss read failed at iter {i} (pid {pid} gone?)", file=sys.stderr)
                continue
            iters.append(i)
            rss_kb.append(rss)
            elapsed = time.monotonic() - start
            print(f"  [{i:>6}/{args.iterations}] rss={rss:>8} KB  elapsed={elapsed:6.1f}s")

    persistent.close()

    if len(iters) < 2:
        print("not enough samples for slope analysis", file=sys.stderr)
        return 1

    # Slope from the second half of the samples, skipping warmup and the
    # backend's first allocations
    half = len(iters) // 2
    slope_kb_per_query = linear_slope(iters[half:], rss_kb[half:])
    delta_kb = rss_kb[-1] - rss_kb[0]

    print()
    print("---")
    print(f"first sample:  iter {iters[0]:>6}  rss {rss_kb[0]:>8} KB")
    print(f"last sample:   iter {iters[-1]:>6}  rss {rss_kb[-1]:>8} KB")
    print(f"delta:                            {delta_kb:>+8} KB")
    print(f"slope (2nd half): {slope_kb_per_query:+.4f} KB per query")
    print()

    verdict = "PASS" if slope_kb_per_query <= args.threshold_kb_per_query else "FAIL"
    print(f"verdict: {verdict} (threshold {args.threshold_kb_per_query} KB/query)")

    if args.json_out:
        with open(args.json_out, "w") as f:
            json.dump({
                "workload": args.query,
                "iterations": args.iterations,
                "samples": [{"iter": i, "rss_kb": r} for i, r in zip(iters, rss_kb)],
                "slope_kb_per_query": slope_kb_per_query,
                "delta_kb": delta_kb,
                "verdict": verdict,
            }, f, indent=2)
        print(f"wrote {args.json_out}")

    return 0 if verdict == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
