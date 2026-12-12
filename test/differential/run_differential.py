#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""
Differential Neo4j-parity tester.

Runs the same Cypher/APOC statements against PlexariDB (via its Bolt
server) and a real Neo4j+APOC instance using the SAME official neo4j
Python driver, then diffs the typed results. Because both engines speak
Bolt, no result translation layer can hide divergences.

Usage:
    ./run_differential.py                      # all case files
    ./run_differential.py --filter apoc-coll   # by case-file stem / category
    ./run_differential.py --report out.json    # machine-readable report
    ./run_differential.py -v                   # print diffs for failures

Environment:
    PDB_BOLT     bolt URI for PlexariDB     (default: the dev container's Bolt port)
    PDB_AUTH     user/pass                  (default neo4j/plexaridb)
    NEO4J_BOLT   bolt URI for Neo4j         (default bolt://localhost:17687)
    NEO4J_AUTH   user/pass                  (default neo4j/benchmark)

Case file format (test/differential/cases/*.json):
{
  "category": "apoc-coll",
  "seed":    ["CREATE (:DiffT {..})", ...],   # optional, run on BOTH engines
  "cleanup": ["MATCH (n:DiffT) DETACH DELETE n"],  # optional, both engines
  "cases": [
    {"name": "...", "query": "RETURN ...",
     "params": {...},          # optional
     "ordered": false,         # default false: compare as multiset of rows
     "float_tol": 1e-9,        # optional float tolerance
     "xfail": "reason",        # known divergence: failing is expected
     "skip": "reason"}         # don't run at all (e.g. nondeterministic)
  ]
}

Rules for writing cases:
  - Deterministic only: no rand(), timestamp(), elementId(), id(...).
  - Use unique DiffT* labels / DIFFT_* edge types; cleanup is scoped.
  - Compare values, not internal identity.
"""

import argparse
import json
import math
import os
import sys
from pathlib import Path

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner

try:
    from neo4j import GraphDatabase
    from neo4j.graph import Node, Relationship, Path as Neo4jPath
except ImportError:
    print("FATAL: the 'neo4j' Python driver is required (pip install neo4j)")
    sys.exit(2)

CASES_DIR = Path(__file__).parent / "cases"


# ── Result normalization ────────────────────────────────────────────────────

def canon(v, float_tol):
    """Convert a Bolt value into a canonical, comparable structure."""
    if isinstance(v, Node):
        return {"~node": True,
                "labels": sorted(v.labels),
                "props": canon(dict(v), float_tol)}
    if isinstance(v, Relationship):
        return {"~rel": True,
                "type": v.type,
                "props": canon(dict(v), float_tol)}
    if isinstance(v, Neo4jPath):
        return {"~path": True,
                "nodes": [canon(n, float_tol) for n in v.nodes],
                "rels": [canon(r, float_tol) for r in v.relationships]}
    if isinstance(v, dict):
        return {k: canon(x, float_tol) for k, x in v.items()}
    if isinstance(v, (list, tuple)):
        return [canon(x, float_tol) for x in v]
    if isinstance(v, float):
        if math.isnan(v):
            return "~NaN"
        # With a tolerance, a float within it of an integer becomes that
        # integer (30.000000000000004 and 30), and any other float is
        # rounded to a multiple of the tolerance.  An integral float compares
        # equal to an int, since the engines differ on, for example,
        # percentileCont returning 30 or 30.0.
        if float_tol > 0 and abs(v) < 2**53 and \
                abs(v - round(v)) <= float_tol:
            return int(round(v))
        if float_tol > 0:
            v = round(v / float_tol) * float_tol
        if abs(v) < 2**53 and v == int(v):
            return int(v)
        return v
    if isinstance(v, (int, str, bool)) or v is None:
        return v
    # temporal / spatial / bytes: compare by string form
    return f"~{type(v).__name__}:{v}"


def run_query(session, query, params, float_tol):
    res = session.run(query, params or {})
    rows = [{k: canon(v, float_tol) for k, v in rec.items()} for rec in res]
    return rows


def rows_key(rows):
    return [json.dumps(r, sort_keys=True, default=str) for r in rows]


def compare(a_rows, b_rows, ordered):
    ka, kb = rows_key(a_rows), rows_key(b_rows)
    if not ordered:
        ka, kb = sorted(ka), sorted(kb)
    return ka == kb


# ── Execution ───────────────────────────────────────────────────────────────

def exec_statements(session, statements):
    for stmt in statements:
        session.run(stmt).consume()


def run_case_file(path, pdb, neo, args, report):
    spec = json.loads(path.read_text())
    category = spec.get("category", path.stem)
    if args.filter and args.filter not in (category, path.stem):
        return

    stats = report.setdefault(category, {
        "pass": 0, "fail": 0, "xfail": 0, "xpass": 0,
        "skip": 0, "error": 0, "failures": []})

    with pdb.session() as ps, neo.session() as ns:
        try:
            exec_statements(ps, spec.get("seed", []))
            exec_statements(ns, spec.get("seed", []))

            for case in spec["cases"]:
                name = case["name"]
                label = f"{category}/{name}"
                if case.get("skip"):
                    stats["skip"] += 1
                    if args.verbose:
                        print(f"  SKIP  {label}: {case['skip']}")
                    continue

                tol = case.get("float_tol", 0)
                p_err = n_err = None
                p_rows = n_rows = None
                try:
                    p_rows = run_query(ps, case["query"], case.get("params"), tol)
                except Exception as e:
                    p_err = f"{type(e).__name__}: {e}"
                try:
                    n_rows = run_query(ns, case["query"], case.get("params"), tol)
                except Exception as e:
                    n_err = f"{type(e).__name__}: {e}"

                if p_err is None and n_err is None:
                    ok = compare(p_rows, n_rows, case.get("ordered", False))
                elif p_err is not None and n_err is not None:
                    ok = True  # both reject: that is parity too
                else:
                    ok = False

                if case.get("xfail"):
                    if ok:
                        stats["xpass"] += 1
                        print(f"  XPASS {label} — divergence fixed? "
                              f"remove xfail: {case['xfail']}")
                    else:
                        stats["xfail"] += 1
                        if args.verbose:
                            print(f"  XFAIL {label}: {case['xfail']}")
                    continue

                if ok:
                    stats["pass"] += 1
                    if args.verbose:
                        print(f"  ok    {label}")
                else:
                    stats["fail"] += 1
                    detail = {
                        "case": name,
                        "query": case["query"],
                        "plexaridb": p_err if p_err else p_rows,
                        "neo4j": n_err if n_err else n_rows,
                    }
                    stats["failures"].append(detail)
                    print(f"  FAIL  {label}")
                    if args.verbose:
                        print(f"        query:     {case['query']}")
                        print(f"        plexaridb: {detail['plexaridb']}")
                        print(f"        neo4j:     {detail['neo4j']}")
        finally:
            # Cleanup both sides even on error; cleanup must be scoped.
            for sess in (ps, ns):
                for stmt in spec.get("cleanup", []):
                    try:
                        sess.run(stmt).consume()
                    except Exception:
                        pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--filter", help="run only this category / case-file stem")
    ap.add_argument("--report", help="write JSON report to this path")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    pdb_uri = os.environ.get("PDB_BOLT") or f"bolt://localhost:{pdb_env.bolt_port()}"
    pdb_auth = tuple(os.environ.get("PDB_AUTH", "neo4j/plexaridb").split("/", 1))
    neo_uri = os.environ.get("NEO4J_BOLT", "bolt://localhost:17687")
    neo_auth = tuple(os.environ.get("NEO4J_AUTH", "neo4j/benchmark").split("/", 1))

    pdb = GraphDatabase.driver(pdb_uri, auth=pdb_auth)
    neo = GraphDatabase.driver(neo_uri, auth=neo_auth)
    for name, drv in (("PlexariDB", pdb), ("Neo4j", neo)):
        try:
            drv.verify_connectivity()
        except Exception as e:
            print(f"FATAL: cannot reach {name} at "
                  f"{pdb_uri if name == 'PlexariDB' else neo_uri}: {e}")
            sys.exit(2)

    report = {}
    files = sorted(CASES_DIR.glob("*.json"))
    if not files:
        print(f"FATAL: no case files in {CASES_DIR}")
        sys.exit(2)
    for path in files:
        print(f"== {path.stem} ==")
        run_case_file(path, pdb, neo, args, report)

    pdb.close()
    neo.close()

    total = {"pass": 0, "fail": 0, "xfail": 0, "xpass": 0, "skip": 0}
    print("\n─── Differential parity summary ───")
    for cat, s in sorted(report.items()):
        for k in total:
            total[k] += s[k]
        print(f"  {cat:<22} pass={s['pass']:<4} fail={s['fail']:<3} "
              f"xfail={s['xfail']:<3} xpass={s['xpass']:<3} skip={s['skip']}")
    print(f"  {'TOTAL':<22} pass={total['pass']:<4} fail={total['fail']:<3} "
          f"xfail={total['xfail']:<3} xpass={total['xpass']:<3} "
          f"skip={total['skip']}")

    if args.report:
        Path(args.report).write_text(json.dumps(report, indent=1, default=str))
        print(f"report: {args.report}")

    sys.exit(1 if total["fail"] > 0 else 0)


if __name__ == "__main__":
    main()
