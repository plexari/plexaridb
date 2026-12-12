#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""
Coverage matrix: which of Neo4j's Cypher built-ins and APOC surface does
PlexariDB implement?

The reference inventory comes from the live Neo4j (`SHOW FUNCTIONS` /
`SHOW PROCEDURES`), so it matches the Neo4j version the report compares
against, with no documentation scraped. PlexariDB support is probed: call
each name with no arguments and classify the error. "Unknown function" /
"ProcedureNotFound" means absent; any other response (success, arity or
type error) proves the name resolves.

Usage:
    ./coverage_report.py                  # summary tables
    ./coverage_report.py --missing apoc.text   # list gaps in a namespace
    ./coverage_report.py --report cov.json
"""

import argparse
import json
import os
import sys
from collections import defaultdict

from neo4j import GraphDatabase

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner

ABSENT_MARKERS = (
    "unknown function",
    "procedurenotfound",
    "not registered",
    "unknown procedure",
)


def neo4j_surface(drv):
    with drv.session() as s:
        fns = list(s.run(
            "SHOW FUNCTIONS YIELD name, category, isBuiltIn "
            "RETURN name, category, isBuiltIn"))
        procs = list(s.run("SHOW PROCEDURES YIELD name RETURN name"))
    builtins = {r["name"]: r["category"] for r in fns if r["isBuiltIn"]}
    apoc_fns = sorted(r["name"] for r in fns if r["name"].startswith("apoc."))
    apoc_procs = sorted(r["name"] for r in procs
                        if r["name"].startswith("apoc."))
    return builtins, apoc_fns, apoc_procs


CONN_ERROR_MARKERS = (
    "defunct", "failed to read", "connection reset", "serviceunavailable",
    "sessionexpired", "connection closed", "broken pipe",
    # a probe can leave the pooled backend in an aborted transaction;
    # every later statement then fails with this, so the probe is retried
    # on a fresh session; otherwise the rest of the run counts as "present"
    "transaction is aborted",
)


def probe(session, query):
    """True if the name resolves, False if the engine reports it unknown;
    None on connection trouble (the caller retries on a fresh session, since
    counting a dead-connection error as "present" would inflate coverage)."""
    try:
        session.run(query).consume()
        return True
    except Exception as e:
        msg = str(e).lower()
        if any(m in msg for m in CONN_ERROR_MARKERS):
            return None
        return not any(m in msg for m in ABSENT_MARKERS)


# Argument shapes tried until one resolves. PlexariDB's expression-position
# APOC bridge resolves by full signature, so an arity mismatch reads as
# "unknown function" — a battery of common shapes avoids false negatives.
# Functions only (no side effects); procedures are probed zero-arg, which
# is arity-independent on both engines.
ARG_SHAPES = [
    "", "'x'", "'x','y'", "'x','y','z'", "1", "1,2", "1.5", "[1,2]",
    "[1,2],[3,4]", "[1,2],1", "[1,2],'x'", "{a:1}", "{a:1},'x'",
    "{a:1},'x',1", "{a:1},{b:2}", "'x',1", "'x',1,'x'", "'x',['y']",
    "1,'x'", "1,'x',1,'x'", "'x',1,'x',1", "1,'x','y'", "[1],[1],1",
    "null",
]


def probe_retry(drv, holder, query):
    """Probe with automatic session replacement on connection errors."""
    for attempt in range(3):
        r = probe(holder[0], query)
        if r is not None:
            return r
        try:
            holder[0].close()
        except Exception:
            pass
        holder[0] = drv.session()
    return False  # persistent connection trouble: count as absent, not present


def probe_function(drv, holder, name):
    for shape in ARG_SHAPES:
        if probe_retry(drv, holder, f"RETURN {name}({shape})"):
            return True
    return False


def probe_phase(make_driver, queries):
    """Probe one phase on its own driver.  A name known to be absent is
    probed before and after the phase and must read absent both times:
    thousands of failing probes can leave pooled backends in states that
    misclassify later probes."""
    out = {}
    drv = make_driver()
    holder = [drv.session()]
    n = 0
    try:
        assert probe_retry(drv, holder, "CALL zz.nope.nope()") is False, \
            "canary probed present before phase — environment untrustworthy"
        for name, query in queries:
            out[name] = probe_retry(drv, holder, query)
            n += 1
            if n % 25 == 0:  # a fresh session every 25 probes, so no state builds up
                holder[0].close()
                holder[0] = drv.session()
        if probe_retry(drv, holder, "CALL zz.nope.nope()") is not False:
            print("WARNING: canary probed present after phase — "
                  "results may be inflated", file=sys.stderr)
    finally:
        holder[0].close()
        drv.close()
    return out


def probe_all(make_driver, builtins, apoc_fns, apoc_procs, label):
    out = {}
    # Procedures first, on a pristine driver, before the noisy
    # function-shape battery.
    out["procedures"] = probe_phase(
        make_driver, [(n, f"CALL {n}()") for n in apoc_procs])
    fn_out = {}
    drv = make_driver()
    holder = [drv.session()]
    n = 0
    try:
        for name in list(builtins) + apoc_fns:
            fn_out[name] = probe_function(drv, holder, name)
            n += 1
            if n % 25 == 0:
                holder[0].close()
                holder[0] = drv.session()
    finally:
        holder[0].close()
        drv.close()
    out["functions"] = fn_out

    # Canary check: known-absent names must read absent, or the run is
    # untrustworthy (poisoned session state).
    with drv.session() as cs:
        for canary in ("zz.nope.nope",):
            if probe(cs, f"CALL {canary}()"):
                print(f"WARNING: canary {canary} probed as present — "
                      f"results may be inflated", file=sys.stderr)
    n_f = sum(out["functions"].values())
    n_p = sum(out["procedures"].values())
    print(f"{label}: {n_f}/{len(out['functions'])} functions, "
          f"{n_p}/{len(out['procedures'])} procedures resolve",
          file=sys.stderr)
    return out


def namespace(name):
    parts = name.split(".")
    return ".".join(parts[:2]) if name.startswith("apoc.") else "cypher-core"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--missing", metavar="NS",
                    help="list PlexariDB gaps in this namespace "
                         "(e.g. apoc.text, cypher-core)")
    ap.add_argument("--report", help="write JSON report")
    args = ap.parse_args()

    pdb_uri = os.environ.get("PDB_BOLT") or f"bolt://localhost:{pdb_env.bolt_port()}"
    pdb_auth = tuple(os.environ.get("PDB_AUTH", "neo4j/plexaridb").split("/", 1))
    neo_uri = os.environ.get("NEO4J_BOLT", "bolt://localhost:17687")
    neo_auth = tuple(os.environ.get("NEO4J_AUTH", "neo4j/benchmark").split("/", 1))

    neo = GraphDatabase.driver(neo_uri, auth=neo_auth)
    neo.verify_connectivity()

    def make_pdb():
        d = GraphDatabase.driver(pdb_uri, auth=pdb_auth)
        d.verify_connectivity()
        return d

    builtins, apoc_fns, apoc_procs = neo4j_surface(neo)
    pdb_cov = probe_all(make_pdb, builtins, apoc_fns, apoc_procs, "PlexariDB")
    neo.close()

    # Aggregate per namespace
    agg = defaultdict(lambda: {"total": 0, "covered": 0, "missing": []})
    for kind in ("functions", "procedures"):
        for name, ok in pdb_cov[kind].items():
            ns = namespace(name)
            key = ns if kind == "functions" else ns + " (proc)"
            agg[key]["total"] += 1
            if ok:
                agg[key]["covered"] += 1
            else:
                agg[key]["missing"].append(name)

    if args.missing:
        for key in sorted(agg):
            if key.startswith(args.missing):
                for name in sorted(agg[key]["missing"]):
                    print(name)
        return

    print(f"{'namespace':<28} {'covered':>8} {'total':>6} {'pct':>6}")
    print("-" * 52)
    tot_c = tot_t = 0
    for key in sorted(agg):
        a = agg[key]
        tot_c += a["covered"]
        tot_t += a["total"]
        pct = 100.0 * a["covered"] / a["total"] if a["total"] else 0
        print(f"{key:<28} {a['covered']:>8} {a['total']:>6} {pct:>5.0f}%")
    print("-" * 52)
    print(f"{'TOTAL':<28} {tot_c:>8} {tot_t:>6} "
          f"{100.0 * tot_c / tot_t:>5.0f}%")

    if args.report:
        with open(args.report, "w") as f:
            json.dump({k: v for k, v in agg.items()}, f, indent=1)
        print(f"report: {args.report}")


if __name__ == "__main__":
    main()
