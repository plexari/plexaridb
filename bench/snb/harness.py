# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""SNB Interactive harness: latency mode, both engines,
value comparison per query.  The read-write mode -- the update streams
replayed at a rate beside the reads, every read value-checked against
the SQL path (every fast path off) in its own snapshot -- is
readwrite.py; the streams' decoder and replayer are updates.py.  There
is no throughput mode.

Usage:
  .venv/bin/python harness.py --engine pg          # latency, PG only
  .venv/bin/python harness.py --engine both        # + Neo4j + value diff
  .venv/bin/python harness.py --only ic2,is1 --params 5
  .venv/bin/python harness.py --pg-port 5434       # the bench (default 5435, the dev container)
"""

import argparse
import json
import statistics
import time

import os

import psycopg2

from queries import READS, EXCLUDED
from params import generate

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
PARAM_CACHE = os.path.join(os.path.dirname(__file__), "params_cache.json")

PG = dict(host="localhost", port=5435, user="postgres", password="postgres", dbname="plexaridb")
NEO4J_URI = "bolt://localhost:17687"
NEO4J_AUTH = ("neo4j", "benchmark")


def cypher_to_pg(cypher, params):
    """Inline $params as literals (identical values both engines)."""
    q = cypher
    for k in sorted(params, key=len, reverse=True):
        v = params[k]
        lit = str(v) if isinstance(v, (int, float)) \
            else "'" + str(v).replace("'", "\\'") + "'"
        q = q.replace("$" + k, lit)
    return q


def pg_run(cur, q, cols):
    sql = "SELECT plexaridb.pdb_cypher(%s)"
    t0 = time.perf_counter()
    cur.execute(sql, (cypher_to_pg(q["cypher"], q["_params"]),))
    rows = [tuple(json.loads(r[0]).get(c) if isinstance(r[0], str)
                  else r[0].get(c) for c in cols)
            for r in cur.fetchall()]
    return rows, (time.perf_counter() - t0) * 1000


def neo_run(session, q, cols):
    # Same 60 s cap the PG side runs under (statement_timeout in
    # pg_connect).  Without it the caps would be asymmetric: a Neo4j run
    # past 60 s would be RECORDED into its p50 while the identical PG run
    # would be an error excluded from ours.
    t0 = time.perf_counter()
    with session.begin_transaction(timeout=60.0) as tx:
        res = tx.run(q["cypher"], **q["_params"])
        rows = [tuple(rec.get(c) for c in cols) for rec in res]
    return rows, (time.perf_counter() - t0) * 1000


def norm(v):
    if isinstance(v, float) and v.is_integer():
        return int(v)
    if isinstance(v, str) and v.lstrip("-").isdigit():
        return int(v)
    return v


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--engine", default="pg", choices=["pg", "both"])
    ap.add_argument("--params", type=int, default=10)
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--only")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--out", default=None)
    ap.add_argument("--pg-port", type=int, default=PG["port"])
    args = ap.parse_args()
    PG["port"] = args.pg_port
    only = set(args.only.split(",")) if args.only else None

    def pg_connect():
        c = psycopg2.connect(**PG)
        c.autocommit = True
        k = c.cursor()
        k.execute("SET plexaridb.expand_csr_topology = on")
        k.execute("SET max_parallel_workers_per_gather = 0")
        k.execute("SET statement_timeout = '60s'")
        k.execute("SELECT count(*) FROM plexaridb.pdb_csr_expand("
                  "ARRAY[2608]::bigint[], 'KNOWS', 0)")  # attach
        return c, k

    conn, cur = pg_connect()

    neo = None
    if args.engine == "both":
        import neo4j
        neo = neo4j.GraphDatabase.driver(NEO4J_URI, auth=NEO4J_AUTH)

    # Parameter generation scans 100M+ edge rows; cache per (seed, n).
    cache_key = "seed%d_n%d" % (args.seed, args.params)
    cache = {}
    if os.path.exists(PARAM_CACHE):
        with open(PARAM_CACHE) as f:
            cache = json.load(f)
    if cache_key in cache:
        paramsets = cache[cache_key]
    else:
        paramsets = generate(conn, n_persons=args.params, seed=args.seed)
        cache[cache_key] = paramsets
        with open(PARAM_CACHE, "w") as f:
            json.dump(cache, f, default=str)
    report = dict(date=time.strftime("%Y-%m-%d"),
                  disclosure="based on LDBC SNB; unofficial parameters "
                             "(seeded sampling, params.py); portable "
                             "query deviations per queries.py notes",
                  excluded=EXCLUDED, queries={})
    failures = 0

    for q in READS:
        short = q["name"].split("_")[0]
        if only and q["name"] not in only and short not in only:
            continue
        lat_pg, lat_neo, mismatches, errors = [], [], 0, []
        spread_pg = []
        for ps in paramsets:
            q["_params"] = {k: ps[k] for k in q["params"]}
            try:
                # One warm-up execution per parameter set, then --runs
                # measured ones, median kept.  Without the warm-up every
                # number is a single cold first-touch run whose page-cache
                # state depends on whichever query ran BEFORE it (a query
                # timed straight after another's timeouts reads a cache
                # that query evicted).  A swing from neighbour
                # interference is not a property of the engine, and a
                # sequential pass that reports it as one is not a
                # baseline.
                pg_run(cur, q, q["cols"])
                reps = []
                for _ in range(max(1, args.runs)):
                    pg_rows, ms = pg_run(cur, q, q["cols"])
                    reps.append(ms)
                ms = statistics.median(reps)
                lat_pg.append(ms)
                # Spread WITHIN one parameter set's repeats, all warm on
                # identical inputs.  Anything but a tight cluster here
                # means the number is being set by machine state, not by
                # the query -- see the instability guard below.
                if len(reps) >= 2 and min(reps) > 0:
                    spread_pg.append(max(reps) / min(reps))
            except Exception as e:
                errors.append("pg: " + str(e).split("\n")[0][:160])
                try:
                    conn.rollback()
                except Exception:
                    # Backend died (timeout kill or host OOM): reconnect
                    # so the rest of the workload still reports.
                    try:
                        conn.close()
                    except Exception:
                        pass
                    conn, cur = pg_connect()
                continue
            if neo:
                try:
                    # IDENTICAL treatment to the PG side: one warm-up
                    # execution, then --runs measured ones, median kept.
                    # A single cold shot would inflate every Neo4j number
                    # and make them bounce between sweeps on identical
                    # inputs.
                    with neo.session() as s:
                        neo_run(s, q, q["cols"])
                        nreps = []
                        for _ in range(max(1, args.runs)):
                            neo_rows, nms = neo_run(s, q, q["cols"])
                            nreps.append(nms)
                    lat_neo.append(statistics.median(nreps))
                    a = [tuple(norm(v) for v in r) for r in pg_rows]
                    b = [tuple(norm(v) for v in r) for r in neo_rows]
                    if a != b:
                        mismatches += 1
                except Exception as e:
                    errors.append("neo4j: " + str(e).split("\n")[0][:160])
        entry = dict(
            n=len(lat_pg),
            pg_p50_ms=round(statistics.median(lat_pg), 1) if lat_pg else None,
            pg_p95_ms=round(sorted(lat_pg)[int(len(lat_pg) * 0.95) - 1], 1)
                if len(lat_pg) >= 2 else None,
            errors=errors[:3], error_count=len(errors),
        )
        # Instability guard.  One cold execution of a query can read many
        # times slower after a neighbour has saturated the page cache, a
        # swing that is not an engine result.  Repeats of the SAME warm
        # query on the SAME parameters must cluster; when they do not,
        # the median is noise and the entry says so rather than letting
        # a clean-looking p50 into an artifact.
        if spread_pg:
            worst = max(spread_pg)
            entry["repeat_spread"] = round(worst, 2)
            if worst >= 3.0:
                entry["unstable"] = True
                entry["unstable_note"] = (
                    "warm repeats on identical parameters varied %.1fx; "
                    "this p50 reflects machine state, not the query" % worst)
                failures += 1
        if neo:
            entry["neo4j_p50_ms"] = (round(statistics.median(lat_neo), 1)
                                     if lat_neo else None)
            entry["value_mismatches"] = mismatches
            if mismatches:
                failures += 1
        if errors:
            failures += 1
        report["queries"][q["name"]] = entry
        print("%-28s n=%-3d pg_p50=%-9s %s %s" % (
            q["name"], entry["n"], entry["pg_p50_ms"],
            ("neo_p50=%s mism=%d" % (entry.get("neo4j_p50_ms"),
                                     mismatches)) if neo else "",
            ("ERRORS=%d %s" % (len(errors), errors[0])) if errors else ""),
            flush=True)

    out = args.out or os.path.join(
        ROOT, "bench", "comparisons",
        "snb_reads_%s.json" % time.strftime("%Y-%m-%d"))
    with open(out, "w") as f:
        json.dump(report, f, indent=1, default=str)
    print("report:", out)
    raise SystemExit(1 if failures else 0)


if __name__ == "__main__":
    main()
