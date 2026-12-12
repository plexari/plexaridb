#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
cypher_smith — random Cypher query generator for crash and DoS fuzzing.

Generates random, mostly valid Cypher queries and runs them through
pdb_cypher() via psql.  Reports any:

  - Backend crash (psql reports the connection closed)
  - Query that runs into --timeout (runaway query, denial of service)

The libFuzzer harnesses cover the PARSER surface; this complements
them by exercising the EXECUTOR with parser-valid inputs.

Why in-tree Python rather than SQLsmith:

  1. SQLsmith generates SQL, not Cypher.  Our SQL surface is
     mostly the pdb_* C functions; the interesting attack surface
     is the Cypher parser+planner+executor chain.
  2. SQLsmith requires libpqxx, autoconf and a build pipeline.  This
     script is one file of standard-library Python, with no
     dependency to vet.
  3. It can target this project's own bug classes (deep nesting, for
     one) rather than SQLsmith's SQL-generic strategy.

Usage:
    python3 tools/cypher_smith.py [options]

    --iterations N    Run N queries (default: 1000)
    --timeout S       Per-query timeout in seconds (default: 5)
    --container C     Docker container name (default: $PDB_CONTAINER, else the
                      dev container)
    --db D            Database (default: plexaridb)
    --seed N          RNG seed (default: time-based)
    --verbose         Print every query
"""

from __future__ import annotations

import argparse
import os
import random
import subprocess
import sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
import time


# Cypher fragments.  Hand-picked: each is parser-valid, each exercises
# a different part of the executor.

LABELS = ["Person", "Company", "Product", "Order", "TestLabel99"]
EDGE_TYPES = ["KNOWS", "WORKS_FOR", "BOUGHT", "RELATED_TO"]
PROPERTIES = ["name", "age", "id", "value", "count"]

RETURN_EXPRS = [
    "n",
    "n.name",
    "count(n)",
    "n.id AS id",
    "id(n)",
    "labels(n)",
    "type(r)",
    "*",
]


def rand_label(rng: random.Random) -> str:
    return rng.choice(LABELS)


def rand_edge_type(rng: random.Random) -> str:
    return rng.choice(EDGE_TYPES)


def rand_property(rng: random.Random) -> str:
    return rng.choice(PROPERTIES)


def rand_literal(rng: random.Random) -> str:
    """A random literal value usable in Cypher."""
    kind = rng.randint(0, 6)
    if kind == 0:
        return str(rng.randint(-100, 1000))
    elif kind == 1:
        return f"{rng.random() * 100:.3f}"
    elif kind == 2:
        return "true" if rng.random() > 0.5 else "false"
    elif kind == 3:
        return "null"
    elif kind == 4:
        # String, in Cypher's single-quote form.  The alphabet has no
        # quote, so nothing needs escaping; ASCII avoids encoding issues.
        chars = "abcdefghij0123456789 "
        s = "".join(rng.choice(chars) for _ in range(rng.randint(1, 16)))
        return f"'{s}'"
    elif kind == 5:
        # List
        n = rng.randint(0, 5)
        elements = [str(rng.randint(0, 100)) for _ in range(n)]
        return f"[{', '.join(elements)}]"
    else:
        # Map
        n = rng.randint(0, 3)
        pairs = [f"{rand_property(rng)}: {rand_literal(rng)}" for _ in range(n)]
        return "{" + ", ".join(pairs) + "}"


def rand_pattern(rng: random.Random) -> str:
    """A random MATCH pattern."""
    nodes = rng.randint(1, 3)
    parts = []
    for i in range(nodes):
        var = f"n{i}"
        lbl = rand_label(rng) if rng.random() > 0.3 else ""
        if lbl:
            parts.append(f"({var}:{lbl})")
        else:
            parts.append(f"({var})")
        if i < nodes - 1:
            et = rand_edge_type(rng) if rng.random() > 0.5 else ""
            if et:
                arrow = rng.choice(["-", "->"])
                parts.append(f"-[:{et}]{arrow}")
            else:
                # Bare connectors: only "--" or "-->" (not "->->" which
                # is invalid syntax — would just inflate the error
                # count without testing anything useful).
                parts.append(rng.choice(["--", "-->"]))
    return "".join(parts)


def gen_query(rng: random.Random) -> str:
    """Generate one random Cypher query."""
    template = rng.randint(0, 9)

    if template == 0:
        # Simple MATCH-RETURN
        return f"MATCH {rand_pattern(rng)} RETURN n0 LIMIT 10"

    elif template == 1:
        # RETURN literal
        return f"RETURN {rand_literal(rng)} AS v"

    elif template == 2:
        # MATCH + label filter, read-only.  Every template must stay
        # read-only: each statement runs under `psql -c`, which commits it,
        # so a DETACH DELETE here would permanently change the target
        # database.
        lbl = rand_label(rng)
        return f"MATCH (n:{lbl}) RETURN count(n) AS cnt LIMIT 1"

    elif template == 3:
        # WITH chain
        return f"WITH {rand_literal(rng)} AS x RETURN x"

    elif template == 4:
        # UNWIND
        return f"UNWIND {rand_literal(rng)} AS x RETURN x LIMIT 100"

    elif template == 5:
        # List comprehension
        return (
            "WITH [1,2,3,4,5] AS xs "
            f"RETURN [x IN xs WHERE x > 2 | x * {rng.randint(1, 10)}] AS r"
        )

    elif template == 6:
        # CASE
        return (
            f"RETURN CASE WHEN {rand_literal(rng)} = {rand_literal(rng)} "
            "THEN 'eq' ELSE 'ne' END AS v"
        )

    elif template == 7:
        # MATCH + WHERE
        prop = rand_property(rng)
        return (
            f"MATCH {rand_pattern(rng)} "
            f"WHERE n0.{prop} = {rand_literal(rng)} "
            "RETURN count(*)"
        )

    elif template == 8:
        # Deeply nested expression (exercise the parser-depth guards)
        depth = rng.randint(5, 30)
        expr = "1"
        for _ in range(depth):
            expr = f"({expr} + 1)"
        return f"RETURN {expr} AS v"

    else:
        # Cartesian product
        return (
            f"MATCH {rand_pattern(rng)}, {rand_pattern(rng)} "
            "RETURN count(*) AS c LIMIT 10"
        )


def run_query(query: str, container: str, db: str, timeout: float) -> dict:
    """Run one Cypher query through docker exec psql.  Return result dict."""
    start = time.time()
    # Cypher → SQL: SELECT pdb_cypher($plxr$ <query> $plxr$).  Dollar
    # quoting needs no escaping, since no template emits the tag.
    sql = f"SELECT pdb_cypher($plxr$ {query} $plxr$);"
    try:
        result = subprocess.run(
            ["docker", "exec", "-i", container,
             "psql", "-U", "postgres", "-d", db, "-Atc", sql],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        elapsed = time.time() - start
        return {
            "query": query,
            "rc": result.returncode,
            "stdout": result.stdout[:200],
            "stderr": result.stderr[:200],
            "elapsed": elapsed,
            "timed_out": False,
            "crashed": "connection to server" in (result.stderr or "").lower()
                       or "server closed" in (result.stderr or "").lower(),
        }
    except subprocess.TimeoutExpired:
        elapsed = time.time() - start
        return {
            "query": query,
            "rc": -1,
            "stdout": "",
            "stderr": "TIMEOUT",
            "elapsed": elapsed,
            "timed_out": True,
            "crashed": False,
        }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--iterations", "-n", type=int, default=1000)
    ap.add_argument("--timeout", type=float, default=5.0)
    ap.add_argument("--container", default=pdb_env.container())
    ap.add_argument("--db", default="plexaridb")
    ap.add_argument("--seed", type=int, default=None)
    ap.add_argument("--verbose", "-v", action="store_true")
    args = ap.parse_args()

    seed = args.seed if args.seed is not None else int(time.time())
    print(f"cypher_smith: seed={seed} iterations={args.iterations} "
          f"timeout={args.timeout}s container={args.container}")
    print()

    rng = random.Random(seed)

    crashes = []
    timeouts = []
    errors = []
    successes = 0
    total_elapsed = 0.0

    for i in range(args.iterations):
        query = gen_query(rng)
        result = run_query(query, args.container, args.db, args.timeout)
        total_elapsed += result["elapsed"]

        if result["crashed"]:
            crashes.append(result)
            print(f"\n[{i+1}] CRASH ({result['elapsed']:.2f}s)")
            print(f"  query: {query[:200]}")
            print(f"  stderr: {result['stderr']}")
        elif result["timed_out"]:
            timeouts.append(result)
            if args.verbose:
                print(f"[{i+1}] TIMEOUT ({result['elapsed']:.2f}s) {query[:100]}")
        elif result["rc"] != 0:
            errors.append(result)
            if args.verbose:
                print(f"[{i+1}] error ({result['elapsed']:.2f}s) {query[:100]}")
        else:
            successes += 1
            if args.verbose:
                print(f"[{i+1}] ok ({result['elapsed']:.2f}s) {query[:100]}")

        # Periodic status
        if (i + 1) % 100 == 0 and not args.verbose:
            print(f"  [{i+1}/{args.iterations}] "
                  f"ok={successes} timeout={len(timeouts)} "
                  f"err={len(errors)} crash={len(crashes)}")

    print()
    print("============================================================")
    print(f"Summary  (seed={seed})")
    print("============================================================")
    print(f"  total runs:     {args.iterations}")
    print(f"  successes:      {successes}")
    print(f"  errors:         {len(errors)} (parse/exec errors, expected)")
    print(f"  timeouts:       {len(timeouts)} (runaway queries — investigate)")
    print(f"  crashes:        {len(crashes)} (backend SIGSEGV — REAL BUG)")
    print(f"  avg time:       {total_elapsed/args.iterations:.3f}s")
    print()

    if crashes:
        print("CRASHES (each is a bug — file in audit-history.md):")
        for c in crashes:
            print(f"  query: {c['query']}")
            print(f"  stderr: {c['stderr']}")
            print()
        return 2

    if timeouts:
        # Timeouts are softer signals: they could be legitimately slow queries
        slow = [t for t in timeouts if t["elapsed"] > args.timeout * 0.9]
        if slow:
            print(f"{len(slow)} queries took close to timeout — DoS candidates:")
            for t in slow[:5]:
                print(f"  {t['elapsed']:.2f}s: {t['query'][:120]}")
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
