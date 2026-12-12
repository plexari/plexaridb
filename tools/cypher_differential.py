#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
cypher_differential — differential testing harness: PlexariDB vs Neo4j.

Runs the same Cypher query against PlexariDB (via psql + pdb_cypher) and
optionally against a reference Neo4j instance (via the bolt driver), then
normalizes and diffs the results.

Why this matters for security
-----------------------------
1. **RLS / tenant-bypass detection.**  If a tenant query returns more
   rows in PlexariDB than in Neo4j (or vice versa), one of two things
   is true: either (a) Cypher semantics genuinely differ on this case
   and we should document it, or (b) one engine is leaking data the
   other isn't.  The differential isolates which.
2. **Parser semantic divergence.**  Random Cypher (cypher_smith) catches
   crashes; the differential catches *silent wrong answers*, which are
   more dangerous because they reach users undetected.
3. **Ground truth for regressions.**  Neo4j has handled Cypher's edge
   cases for many years, so for a new Cypher feature "matches Neo4j" is
   a stronger correctness claim than "matches a hand-written test".

Why not bundled into cypher_smith
---------------------------------
cypher_smith targets the *executor* with parser-valid noise and is
primarily a crash / DoS finder.  Differential needs a reference engine
running, real graph data, and result normalization, a different shape
of problem.  Keeping them separate lets cypher_smith stay a
standard-library Python script with no dependency.

Status / scope
--------------
This is the *harness*, the infrastructure for differential runs.  The
*test corpus* (curated queries with known interesting properties) and its
own runner live in `test/differential/`.

The harness has three modes:

    --mode=plexaridb-only   Run query against PlexariDB, print normalized
                            result.  No Neo4j required.  Useful for
                            regression-baseline capture.
    --mode=neo4j-only       Run query against Neo4j, print normalized
                            result.  Useful for capturing a ground-truth
                            expected output.
    --mode=diff             Run against both, print diff (the default).

Connection config (env vars, all optional):
    PDB_CONTAINER             docker container name      (default: the dev container)
    PLEXARIDB_DB              database name              (default: plexaridb)
    NEO4J_URI                 bolt://host:port           (default: bolt://localhost:7687)
    NEO4J_USER                username                   (default: neo4j)
    NEO4J_PASSWORD            password                   (default: neo4j)

The neo4j Python driver is imported only when a Neo4j query runs.  If it
is not installed, the diff and neo4j-only modes stop before the first
query with exit status 2; plexaridb-only does not need it.

Exit status: 1 when any query's results differ between the engines, 2
when the driver is missing, 0 otherwise.

Supply-chain note
-----------------
The neo4j Python driver is a single dependency from neo4j.com (the
upstream).  Only this differential harness uses it, and the harness is
opt-in (a developer runs `pip install neo4j` to enable it).  The
extension, CI and the default build don't need it.  Without the driver,
--mode=plexaridb-only never imports it.

Usage:
    # Capture a PlexariDB result
    python3 tools/cypher_differential.py --mode=plexaridb-only \\
        --query "MATCH (n:Person) RETURN n.name LIMIT 5"

    # Diff against a running Neo4j
    NEO4J_URI=bolt://localhost:7687 \\
        python3 tools/cypher_differential.py \\
        --query "MATCH (n:Person) RETURN n.name LIMIT 5"

    # Read queries from a file (one per line; # starts a comment line)
    python3 tools/cypher_differential.py --query-file queries.cypher

Exit status: 1 when more than one query ran in diff mode and any
mismatched; otherwise 0, including for a single mismatched --query.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
from typing import Any


def run_plexaridb(query: str, container: str, db: str, timeout: int = 30) -> dict[str, Any]:
    """Run query via pdb_cypher and return normalized result."""
    escaped = query.replace("'", "''")
    sql = f"SELECT pdb_cypher('{escaped}')"
    cmd = [
        "docker", "exec", "-i", container,
        "psql", "-U", "postgres", "-d", db,
        "-A", "-t", "-c", sql,
    ]
    try:
        proc = subprocess.run(
            cmd, capture_output=True, text=True, timeout=timeout
        )
    except subprocess.TimeoutExpired:
        return {"engine": "plexaridb", "error": "timeout", "rows": None}

    if proc.returncode != 0:
        return {
            "engine": "plexaridb",
            "error": proc.stderr.strip(),
            "rows": None,
        }

    out = proc.stdout.strip()
    # pdb_cypher returns JSONB per row, one JSON value per line.  Parse each.
    rows: list[Any] = []
    for line in out.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            rows.append({"_raw": line})

    return {"engine": "plexaridb", "error": None, "rows": rows}


def run_neo4j(query: str, uri: str, user: str, password: str, timeout: int = 30) -> dict[str, Any]:
    """Run query via the neo4j bolt driver and return normalized result."""
    try:
        from neo4j import GraphDatabase
    except ImportError:
        return {
            "engine": "neo4j",
            "error": "neo4j driver not installed (pip install neo4j)",
            "rows": None,
        }

    rows: list[Any] = []
    driver = None
    try:
        driver = GraphDatabase.driver(uri, auth=(user, password))
        with driver.session() as session:
            result = session.run(query, timeout=timeout)
            for record in result:
                rows.append(dict(record))
    except Exception as exc:  # noqa: BLE001 — surface any error
        return {"engine": "neo4j", "error": str(exc), "rows": None}
    finally:
        if driver is not None:
            # Close the driver (connection pool) even on exception so
            # long differential runs don't leak a TCP connection per
            # failed query.
            try:
                driver.close()
            except Exception:
                pass

    return {"engine": "neo4j", "error": None, "rows": rows}


def normalize_rows(rows: list[Any] | None) -> Any:
    """Sort-and-canonicalize rows so order-independent diff works.

    Cypher RETURN order is unspecified unless ORDER BY is given.  For
    differential testing we sort by stringified JSON so the diff is
    deterministic across engines.
    """
    if rows is None:
        return None
    return sorted(
        (json.dumps(r, sort_keys=True, default=str) for r in rows)
    )


def diff(a: dict[str, Any], b: dict[str, Any]) -> dict[str, Any]:
    """Compare two engine results.  Return a structured diff."""
    na, nb = normalize_rows(a["rows"]), normalize_rows(b["rows"])

    if a["error"] and b["error"]:
        return {
            "verdict": "both-errored",
            "plexaridb_error": a["error"],
            "neo4j_error": b["error"],
        }
    if a["error"] and not b["error"]:
        return {
            "verdict": "plexaridb-only-error",
            "plexaridb_error": a["error"],
            "neo4j_row_count": len(b["rows"]),
        }
    if b["error"] and not a["error"]:
        return {
            "verdict": "neo4j-only-error",
            "neo4j_error": b["error"],
            "plexaridb_row_count": len(a["rows"]),
        }
    if na == nb:
        return {"verdict": "match", "row_count": len(a["rows"])}

    # Row sets differ.  Surface which rows are unique to each.
    set_a, set_b = set(na or []), set(nb or [])
    only_a = sorted(set_a - set_b)
    only_b = sorted(set_b - set_a)
    return {
        "verdict": "mismatch",
        "plexaridb_only": only_a[:10],   # cap to avoid noisy output
        "neo4j_only": only_b[:10],
        "plexaridb_count": len(a["rows"]),
        "neo4j_count": len(b["rows"]),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="PlexariDB / Neo4j differential")
    parser.add_argument("--query", help="Cypher query (single)")
    parser.add_argument("--query-file", help="File with one Cypher query per line")
    parser.add_argument(
        "--mode",
        choices=["diff", "plexaridb-only", "neo4j-only"],
        default="diff",
    )
    parser.add_argument("--container", default=pdb_env.container())
    parser.add_argument("--db", default=os.environ.get("PLEXARIDB_DB", "plexaridb"))
    parser.add_argument("--neo4j-uri", default=os.environ.get("NEO4J_URI", "bolt://localhost:7687"))
    parser.add_argument("--neo4j-user", default=os.environ.get("NEO4J_USER", "neo4j"))
    parser.add_argument("--neo4j-password", default=os.environ.get("NEO4J_PASSWORD", "neo4j"))
    parser.add_argument("--timeout", type=int, default=30)
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()

    if not args.query and not args.query_file:
        parser.error("--query or --query-file is required")

    queries: list[str] = []
    if args.query:
        queries.append(args.query)
    if args.query_file:
        with open(args.query_file) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#"):
                    queries.append(line)

    if args.mode in ("diff", "neo4j-only"):
        try:
            import neo4j  # noqa: F401
        except ImportError:
            print("cypher_differential: the neo4j driver is not installed "
                  "(pip install neo4j); --mode=plexaridb-only runs without it",
                  file=sys.stderr)
            return 2

    n_match = n_mismatch = n_error = 0

    for q in queries:
        if args.verbose:
            print(f"--- query: {q}")

        result: dict[str, Any] = {"query": q}
        if args.mode in ("diff", "plexaridb-only"):
            result["plexaridb"] = run_plexaridb(q, args.container, args.db, args.timeout)
        if args.mode in ("diff", "neo4j-only"):
            result["neo4j"] = run_neo4j(q, args.neo4j_uri, args.neo4j_user, args.neo4j_password, args.timeout)

        if args.mode == "diff":
            result["diff"] = diff(result["plexaridb"], result["neo4j"])
            verdict = result["diff"]["verdict"]
            if verdict == "match":
                n_match += 1
            elif verdict == "mismatch":
                n_mismatch += 1
            else:
                n_error += 1

        print(json.dumps(result, indent=2, default=str))

    if args.mode == "diff" and len(queries) > 1:
        print(json.dumps({
            "summary": {
                "total": len(queries),
                "match": n_match,
                "mismatch": n_mismatch,
                "errored": n_error,
            }
        }, indent=2))
    return 1 if n_mismatch else 0


if __name__ == "__main__":
    sys.exit(main())
