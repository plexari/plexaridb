# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Reads under sustained writes (based on LDBC SNB, not official LDBC
results).

Writer processes replay the update streams (`updates.py`) at a set
rate while this process cycles the LDBC reads.  Every read records its
latency, which fast paths served it (the session-local counters, SQL
path) and the store's state at that moment (`pdb_graph_store_health`,
the node epoch).  Two truth checks, both PlexariDB against itself:

- per sample, for the queries whose SQL path (every fast path off; the
  output calls it the row path, and the served run the tiered one) is
  tractable: the same statement with every fast path off in the same
  snapshot (a REPEATABLE READ transaction holding both runs).  Which
  queries are tractable is measured, not assumed: `--probe` runs each
  query's SQL path once under `--truth-timeout` first.  At the largest
  scale factors none is: with the id probe or the CSR topology off,
  even IS1 (an id anchor and one hop) runs for tens of seconds, so the
  probe is opt-in and the per-sample check runs only for the queries
  `--truth-queries` names or the probe admits.
- at the end, for every query: the writers stopped, each query read
  through the fast paths on the accumulated delta, then the store rebuilt
  and each read again from the new base -- the same data, so the rows
  must be the same.  This checks the overlay's answer on the most
  loaded state the run reached, with no timeout problem.

A mismatch is a wrong answer and fails the run; a refusal (an ERROR)
is counted, never hidden.

    .venv/bin/python readwrite.py --dir <streams> --rate 50 --writers 2 \
        --duration 900 --path both --out ../comparisons/snb_read_write_sf100.json
"""
import argparse
import json
import sys
import multiprocessing
import os
import statistics
import time

import psycopg2

from queries import READS
import updates

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

# The counters whose movement says a fast path served the read.  The
# SPI DAG engine's counter records a fast path that returned no result
# and handed the read on, not a serve.
TIER_COUNTERS = [
    "pdb_csr_topo_hits", "pdb_csr_topk_hits", "pdb_native_chain_hits",
    "pdb_native_frontier_hits", "pdb_count_store_hits",
    "pdb_subq_csr_probe_hits", "pdb_shortest_csr_hits",
    "pdb_varexpand_level_hits", "pdb_pattern_comp_native_hits",
    "pdb_gai_stats_hits", "pdb_hot_id_probe_hits", "pdb_degree_two_hop_hits",
    "pdb_chained_native_hits", "pdb_gai_hub_hits",
]
DECLINE_COUNTERS = ["pdb_allsp_spi_dag_hits"]

# The differential switches: every one documents "results are identical
# either way".  Off together, a read takes the SQL path.
ROW_PATH_GUCS = [
    "plexaridb.expand_csr_topology", "plexaridb.count_store_paths",
    "plexaridb.exec_native_chain", "plexaridb.subq_degree_probe",
    "plexaridb.scan_hot_id_probe", "plexaridb.scan_topk_index",
    "plexaridb.varexpand_csr_friends",
]

# Delta entries per edge op (an edge is two topology entries, one at
# each end) times the overlay's cap in touched nodes (nodes the delta
# may change).  The overlay's cap is the server's
# plexaridb.delta_capacity, which main() reads with SHOW before the run.
# A delta with more entries than this cannot be under the cap; fewer may
# or may not be (an entry's owner may repeat), so the bucket is a bound,
# not the cap's exact edge, and the served flag carries the truth per
# sample.
ENTRIES_PER_EDGE_OP = 2
CAP_ENTRIES = [None]        # set from the server in main()
READ_TIMEOUT_S = [120]      # the per-read cap on both paths; --read-timeout sets it


def cypher_to_pg(cypher, params):
    q = cypher
    for k in sorted(params, key=len, reverse=True):
        v = params[k]
        lit = str(v) if isinstance(v, (int, float)) \
            else "'" + str(v).replace("'", "\\'") + "'"
        q = q.replace("$" + k, lit)
    return q


def norm(v):
    if isinstance(v, float) and v.is_integer():
        return int(v)
    if isinstance(v, str) and v.lstrip("-").isdigit():
        return int(v)
    return v


def rows_equal(a, b):
    return [tuple(norm(v) for v in r) for r in a] == [tuple(norm(v) for v in r) for r in b]


def regime(health, epoch_fresh):
    """The store's regime at a sample, from its health row."""
    if not health.get("loaded", True):
        return "unloaded"
    if health.get("dropped_count", 0) > 0 or health.get("stale"):
        return "dropped"
    pending = health.get("delta_pending", 0) or 0
    if pending == 0:
        return "fresh" if epoch_fresh else "node_epoch_stale"
    if CAP_ENTRIES[0] is None:
        raise RuntimeError("the delta cap is unknown: main() reads it from the server first")
    if pending >= CAP_ENTRIES[0]:
        return "over_cap"
    return "under_cap"


def summarize(samples):
    """Per query, per path, per regime: n, p50, p95, served fraction,
    errors, and the samples checked against the row path with the
    mismatches among them -- null, never 0, when none was checked: an
    unchecked count is not a clean one."""
    out = {}
    for s in samples:
        key = (s["query"], s["path"], s["regime"])
        b = out.setdefault(key, dict(n=0, lat=[], served=0, mismatches=0, checked=0, errors=0))
        b["n"] += 1
        if s.get("error"):
            b["errors"] += 1
            continue
        b["lat"].append(s["latency_ms"])
        if s.get("served"):
            b["served"] += 1
        if s.get("truth"):
            b["checked"] += 1
        if s.get("mismatch"):
            b["mismatches"] += 1
    table = {}
    for (q, path, reg), b in sorted(out.items()):
        lat = sorted(b["lat"])
        entry = dict(n=b["n"], errors=b["errors"], checked=b["checked"],
                     mismatches=b["mismatches"] if b["checked"] else None,
                     served=b["served"],
                     p50_ms=round(statistics.median(lat), 1) if lat else None,
                     p95_ms=round(lat[max(0, int(len(lat) * 0.95) - 1)], 1) if len(lat) >= 2 else None)
        table.setdefault(q, {}).setdefault(path, {})[reg] = entry
    return table


def health_row(cur):
    cur.execute("SELECT loaded, stale, delta_pending, delta_capacity, delta_full_pct, "
                "dropped_count, last_build_time FROM plexaridb.pdb_graph_store_health()")
    r = cur.fetchone()
    cur.execute("SELECT live, built FROM plexaridb.pdb_store_node_epoch")
    e = cur.fetchone()
    return dict(loaded=r[0], stale=r[1], delta_pending=r[2], delta_capacity=r[3],
                delta_full_pct=r[4], dropped_count=r[5],
                last_build_time=str(r[6]) if r[6] else None,
                epoch_live=e[0], epoch_built=e[1])


def counters(cur):
    cur.execute("SELECT " + ", ".join("plexaridb.%s()" % c for c in TIER_COUNTERS + DECLINE_COUNTERS))
    r = cur.fetchone()
    return dict(zip(TIER_COUNTERS + DECLINE_COUNTERS, r))


def read_sql(conn, cur, q, params, truth=True, truth_timeout_s=600):
    """One read on the SQL path: the tiered run, its counters, then the
    row-path run in the same snapshot.  Returns the sample fields.

    The row path is what the fast paths replace, and at the largest
    scale factors it can take minutes where a fast path takes
    milliseconds (IC1's three-hop walk over the heap), so the truth run
    has its own statement timeout; a truth
    run that times out is recorded as `truth_timeout`, neither a
    mismatch nor a pass."""
    sql = "SELECT plexaridb.pdb_cypher(%s)"
    text = cypher_to_pg(q["cypher"], params)
    cols = q["cols"]

    def rows_of(raw):
        return [tuple((json.loads(r[0]) if isinstance(r[0], str) else r[0]).get(c) for c in cols)
                for r in raw]

    out = dict(served=False, mismatch=False, error=None, moved={})
    cur.execute("BEGIN ISOLATION LEVEL REPEATABLE READ")
    try:
        before = counters(cur)
        t0 = time.perf_counter()
        cur.execute(sql, (text,))
        rows_a = rows_of(cur.fetchall())
        out["latency_ms"] = (time.perf_counter() - t0) * 1000
        out["rows"] = rows_a
        after = counters(cur)
        moved = {k: after[k] - before[k] for k in TIER_COUNTERS if after[k] != before[k]}
        out["moved"] = moved
        out["served"] = bool(moved)
        out["declined_to_spi"] = any(after[k] != before[k] for k in DECLINE_COUNTERS)
        if truth:
            for g in ROW_PATH_GUCS:
                cur.execute("SET LOCAL %s = off" % g)
            cur.execute("SET LOCAL statement_timeout = %s", ("%ds" % int(truth_timeout_s),))
            t1 = time.perf_counter()
            try:
                cur.execute(sql, (text,))
                rows_b = rows_of(cur.fetchall())
                out["row_path_ms"] = (time.perf_counter() - t1) * 1000
                out["truth"] = True
                out["mismatch"] = not rows_equal(rows_a, rows_b)
                if out["mismatch"]:
                    out["mismatch_detail"] = dict(tiered=rows_a[:5], row_path=rows_b[:5],
                                                  tiered_n=len(rows_a), row_path_n=len(rows_b))
            except Exception as e:
                msg = str(e).split("\n")[0]
                if "statement timeout" in msg:
                    out["truth_timeout"] = True
                    out["row_path_ms"] = (time.perf_counter() - t1) * 1000
                    cur.execute("ROLLBACK")
                    return out
                raise
        cur.execute("COMMIT")
    except Exception as e:
        out["error"] = str(e).split("\n")[0][:200]
        try:
            cur.execute("ROLLBACK")
        except Exception:
            pass
    return out


def read_bolt(session, q, params, timeout_s=120.0):
    """One read on the Bolt path, under the same cap as the SQL side's
    statement timeout (the sidecar's own is an hour): a read past the
    cap is an error sample, and the loop goes on."""
    out = dict(served=None, mismatch=None, error=None)
    t0 = time.perf_counter()
    try:
        with session.begin_transaction(timeout=timeout_s) as tx:
            res = tx.run(q["cypher"], **params)
            _ = [rec for rec in res]
        out["latency_ms"] = (time.perf_counter() - t0) * 1000
    except Exception as e:
        out["error"] = str(e).split("\n")[0][:200]
    return out


def writer_main(k, n, streams_dir, offset, rate, stop, pg_port, out_path):
    """One writer: every n-th event from the merged streams, from
    `offset`, at `rate` events per second, until `stop` is set."""
    import updates

    def reconnect():
        return psycopg2.connect(host="localhost", port=pg_port, user="postgres",
                                password="postgres", dbname="plexaridb")
    conn = reconnect()
    ev = updates.merged_events(os.path.join(streams_dir, "updateStream_0_0_person.csv"),
                               os.path.join(streams_dir, "updateStream_0_0_forum.csv"))
    for _ in range(offset):
        next(ev, None)

    def mine():
        for i, ln in enumerate(ev):
            if stop.is_set():
                return
            if i % n == k:
                yield ln

    def on_event(t):
        if stop.is_set():
            raise StopIteration
    try:
        tally = updates.replay(conn, mine(), rate=rate, dry_run=False, reconnect=reconnect)
    except StopIteration:
        tally = dict(events=None)
    with open(out_path, "w") as f:
        json.dump(tally, f, indent=1)


def probe_truth_feasibility(conn, cur, reads, timeout_s):
    """Each query's row path once: the ones that answer within the
    timeout are checked per sample; the rest are reported as
    intractable and left to the final-state check."""
    tractable, table = {}, {}
    for q in reads:
        r = read_sql(conn, cur, q, q["_params"], truth=True, truth_timeout_s=timeout_s)
        if r.get("truth"):
            tractable[q["name"]] = True
            table[q["name"]] = dict(row_path_ms=round(r["row_path_ms"], 1), tiered_ms=round(r["latency_ms"], 1))
        else:
            tractable[q["name"]] = False
            table[q["name"]] = dict(row_path_ms=None, timed_out=bool(r.get("truth_timeout")),
                                    error=r.get("error"))
        print("probe %-26s tiered=%s row_path=%s" % (
            q["name"], table[q["name"]].get("tiered_ms"),
            table[q["name"]].get("row_path_ms") or ("TIMEOUT" if r.get("truth_timeout") else r.get("error"))),
            flush=True)
    return tractable, table


def final_state_truth(conn, cur, reads):
    """The writers stopped: every query through the fast paths on the
    delta as it stands, then a rebuild, then every query from the new
    base.  Returns per query: the two latencies, the row counts, and
    whether the rows agree."""
    before = {}
    for q in reads:
        r = read_sql(conn, cur, q, q["_params"], truth=False)
        before[q["name"]] = r
    h0 = health_row(cur)
    t0 = time.perf_counter()
    # A rebuild at the largest scale factors takes many minutes; the
    # session's read timeout must not cut it.
    cur.execute("SET statement_timeout = 0")
    built = None
    try:
        cur.execute("SELECT plexaridb.pdb_graph_store_build()")
        built = cur.fetchone()[0]
    finally:
        cur.execute("SET statement_timeout = %s", ("%ds" % READ_TIMEOUT_S[0],))
    # A build returns false when another is in progress -- the
    # janitor's one-shot pass starts within a second of the buffer
    # overflowing, and a run whose buffer filled near its end meets it
    # here.  The check needs the rebuilt base, whoever builds it: wait
    # for the store to come back fresh (up to an hour).
    waited = 0
    while built is False and waited < 3600:
        h = health_row(cur)
        if h.get("loaded") and not h.get("stale") and not h.get("dropped_count"):
            break
        time.sleep(10)
        waited += 10
    rebuild_s = time.perf_counter() - t0
    out = dict(rebuild_s=round(rebuild_s, 1), health_before=h0,
               build_waited_s=waited if built is False else 0, queries={})
    for q in reads:
        a = before[q["name"]]
        b = read_sql(conn, cur, q, q["_params"], truth=False)
        same = None
        if a.get("rows") is not None and b.get("rows") is not None:
            same = rows_equal(a["rows"], b["rows"])
        out["queries"][q["name"]] = dict(
            delta_ms=round(a["latency_ms"], 1) if "latency_ms" in a else None,
            rebuilt_ms=round(b["latency_ms"], 1) if "latency_ms" in b else None,
            delta_served=a.get("served"), rebuilt_served=b.get("served"),
            delta_error=a.get("error"), rebuilt_error=b.get("error"),
            delta_rows=len(a["rows"]) if a.get("rows") is not None else None,
            rebuilt_rows=len(b["rows"]) if b.get("rows") is not None else None,
            same=same)
        print("final %-26s delta=%s ms rebuilt=%s ms same=%s" % (
            q["name"], out["queries"][q["name"]]["delta_ms"],
            out["queries"][q["name"]]["rebuilt_ms"], same), flush=True)
    return out


def paramset_from_seed(cur, seed):
    """The run's parameters from one seed of the comparisons
    harness (bench/comparisons/params/ldbc_real_sf100.json): the seed's
    person and its companions, plus the few names the SNB reads need
    that the seed does not carry, looked up once (a friend's first name,
    two countries, a year) and disclosed."""
    p = dict(personId=seed["person_id"], person1Id=seed["person_id"],
             person2Id=seed["ic13_target"], tagName=seed["ic6_tag"],
             maxDate=seed["ic9_max_date"], startDate=seed["ic4_start_date"],
             endDate=seed["ic4_end_date"], minDate=seed["ic4_start_date"],
             month=seed["ic10_month"], messageId=seed["message_id"],
             year=2010)
    cur.execute("SELECT plexaridb.pdb_cypher(%s)",
                ("MATCH (p:Person {id: %d})-[:KNOWS]-(f:Person) RETURN f.firstName AS n ORDER BY n LIMIT 1"
                 % seed["person_id"],))
    r = cur.fetchone()
    p["firstName"] = (json.loads(r[0]) if isinstance(r[0], str) else r[0])["n"] if r else "John"
    # Through the label index: a node_type filter over pdb_nodes is a
    # scan of every node, and so is a range on node_id.
    cur.execute("SELECT plexaridb.pdb_cypher(%s)",
                ("MATCH (p:Place) WHERE p.type = 'country' RETURN p.name AS name ORDER BY name LIMIT 2",))
    names = [(json.loads(r[0]) if isinstance(r[0], str) else r[0])["name"] for r in cur.fetchall()]
    if len(names) < 2:
        names = ["India", "China"]
    p["countryX"], p["countryY"] = names[0], names[1]
    p["countryName"] = names[0]
    return p


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True, help="the update streams' directory")
    ap.add_argument("--rate", type=float, default=0.0, help="total events per second (0: no writers)")
    ap.add_argument("--writers", type=int, default=1)
    ap.add_argument("--offset", type=int, default=0, help="events into the merged stream to start at")
    ap.add_argument("--duration", type=float, default=600.0, help="seconds of reads")
    ap.add_argument("--path", default="sql", choices=["sql", "bolt", "both"])
    ap.add_argument("--only")
    ap.add_argument("--seed-label", default="q50")
    ap.add_argument("--no-truth", action="store_true")
    ap.add_argument("--truth-every", type=int, default=3,
                    help="value-check every N-th sample of each query (1: all)")
    ap.add_argument("--truth-timeout", type=int, default=120, help="seconds for a row-path run")
    ap.add_argument("--probe", action="store_true",
                    help="measure each query's row path once and value-check the tractable ones per sample")
    ap.add_argument("--truth-queries", default=None,
                    help="the queries to value-check per sample (skips the feasibility probe)")
    ap.add_argument("--no-final-truth", dest="final_truth", action="store_false",
                    help="skip the end-of-run rebuild and its comparison")
    ap.add_argument("--read-timeout", type=int, default=120, help="seconds per read, both paths")
    ap.add_argument("--pg-port", type=int, default=5434)
    ap.add_argument("--bolt-port", type=int, default=7688)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()
    only = set(args.only.split(",")) if args.only else None

    READ_TIMEOUT_S[0] = args.read_timeout

    def connect():
        c = psycopg2.connect(host="localhost", port=args.pg_port, user="postgres",
                             password="postgres", dbname="plexaridb")
        c.autocommit = True
        k = c.cursor()
        k.execute("SET max_parallel_workers_per_gather = 0")
        k.execute("SET statement_timeout = %s", ("%ds" % args.read_timeout,))
        k.execute("SET plexaridb.cypher_supernode_degree_cap = 0")
        return c, k

    conn, cur = connect()
    crashes = []

    # The overlay's cap is a server-start setting, so one read serves the
    # whole run.
    cur.execute("SHOW plexaridb.delta_capacity")
    CAP_ENTRIES[0] = ENTRIES_PER_EDGE_OP * int(cur.fetchone()[0])

    with open(os.path.join(ROOT, "bench", "comparisons", "params", "ldbc_real_sf100.json")) as f:
        sets = json.load(f)["sets"]
    seed = next(s for s in sets if s["label"] == args.seed_label)
    params = paramset_from_seed(cur, seed)

    reads = [q for q in READS if not only or q["name"] in only or q["name"].split("_")[0] in only]
    for q in reads:
        q["_params"] = {k: params[k] for k in q["params"]}

    bolt = None
    if args.path in ("bolt", "both"):
        import neo4j
        bolt = neo4j.GraphDatabase.driver("bolt://localhost:%d" % args.bolt_port,
                                          auth=("neo4j", "password"))

    tractable, feasibility = {}, {}
    if args.truth_queries:
        names = set(args.truth_queries.split(","))
        tractable = {q["name"]: (q["name"] in names or q["name"].split("_")[0] in names) for q in reads}
        feasibility = dict(given=sorted(n for n, ok in tractable.items() if ok))
    elif args.probe and args.path in ("sql", "both") and not args.no_truth:
        print("truth feasibility probe (%d s each)..." % args.truth_timeout, flush=True)
        tractable, feasibility = probe_truth_feasibility(conn, cur, reads, args.truth_timeout)

    stop = multiprocessing.Event()
    writers, tallies = [], []
    if args.rate > 0:
        for k in range(args.writers):
            tp = args.out + ".writer%d.json" % k
            pr = multiprocessing.Process(target=writer_main, args=(
                k, args.writers, args.dir, args.offset, args.rate / args.writers,
                stop, args.pg_port, tp))
            pr.start()
            writers.append(pr)
            tallies.append(tp)

    samples = []
    seen = {}
    t_start = time.time()
    try:
        while time.time() - t_start < args.duration:
            for q in reads:
                if time.time() - t_start >= args.duration:
                    break
                try:
                    h = health_row(cur)
                except (psycopg2.OperationalError, psycopg2.InterfaceError) as e:
                    # The server went away (a backend crash restarts every
                    # backend): record it, reconnect when it is back, go on.
                    crashes.append(dict(t=round(time.time() - t_start, 1), error=str(e).split("\n")[0][:160]))
                    print("%6.0fs SERVER LOST: %s" % (time.time() - t_start, crashes[-1]["error"]), flush=True)
                    while time.time() - t_start < args.duration:
                        time.sleep(5)
                        try:
                            conn, cur = connect()
                            break
                        except Exception:
                            continue
                    else:
                        break
                    continue
                reg = regime(h, h["epoch_live"] == h["epoch_built"])
                base = dict(query=q["name"], t=round(time.time() - t_start, 1), regime=reg,
                            delta_pending=h["delta_pending"], stale=h["stale"],
                            dropped=h["dropped_count"], last_build=h["last_build_time"],
                            epoch=(h["epoch_live"], h["epoch_built"]))
                if args.path in ("sql", "both"):
                    k = seen.get(q["name"], 0)
                    seen[q["name"]] = k + 1
                    check = (not args.no_truth) and (k % max(1, args.truth_every) == 0)
                    s = dict(base, path="sql")
                    s.update(read_sql(conn, cur, q, q["_params"],
                                      truth=check and tractable.get(q["name"], False),
                                      truth_timeout_s=args.truth_timeout))
                    s["rows_n"] = len(s.pop("rows", []) or [])
                    samples.append(s)
                    print("%6.0fs %-16s %-26s sql %8s ms served=%-5s %s%s%s" % (
                        s["t"], reg, q["name"],
                        ("%.1f" % s["latency_ms"]) if "latency_ms" in s else "-",
                        s.get("served"),
                        ("truth=%.0fms " % s["row_path_ms"]) if s.get("truth") else
                        ("truth=TIMEOUT " if s.get("truth_timeout") else ""),
                        "MISMATCH " if s.get("mismatch") else "",
                        ("ERROR " + s["error"]) if s.get("error") else ""), flush=True)
                if bolt is not None:
                    s = dict(base, path="bolt")
                    with bolt.session() as sess:
                        s.update(read_bolt(sess, q, q["_params"], timeout_s=float(args.read_timeout)))
                    samples.append(s)
                    print("%6.0fs %-10s %-26s bolt %7s ms %s" % (
                        s["t"], reg, q["name"],
                        ("%.1f" % s["latency_ms"]) if "latency_ms" in s else "-",
                        ("ERROR " + s["error"]) if s.get("error") else ""), flush=True)
    finally:
        stop.set()
        for pr in writers:
            pr.join(timeout=120)
            if pr.is_alive():
                pr.terminate()

    try:
        cur.execute("SELECT 1")
    except Exception:
        try:
            conn, cur = connect()
        except Exception as e:
            print("no connection for the final check:", e, flush=True)
    final = None
    if args.final_truth and args.path in ("sql", "both"):
        print("final-state truth: reads on the delta, a rebuild, reads on the base...", flush=True)
        try:
            final = final_state_truth(conn, cur, reads)
        except Exception as e:
            final = dict(error=str(e).split("\n")[0][:200])
            print("final-state truth failed:", final["error"], flush=True)
            try:
                conn.rollback()
            except Exception:
                pass

    wt = []
    for tp in tallies:
        try:
            with open(tp) as f:
                wt.append(json.load(f))
        except Exception:
            wt.append(None)
    # What was checked, apart: a per-sample count is a claim only when the
    # row path answered some samples; the final-state comparisons are their
    # own count.  Unchecked is null, never 0.
    truth_checked = sum(1 for s in samples if s.get("truth"))
    truth_timeouts = sum(1 for s in samples if s.get("truth_timeout"))
    sample_mismatches = (sum(1 for s in samples if s.get("mismatch"))
                         if truth_checked else None)
    final_mismatches = (sum(1 for v in final["queries"].values() if v["same"] is False)
                        if final is not None and "queries" in final else None)
    checked_parts = [m for m in (sample_mismatches, final_mismatches) if m is not None]
    mismatches = sum(checked_parts) if checked_parts else None
    report = dict(
        date=time.strftime("%Y-%m-%d"),
        disclosure="based on LDBC SNB; unofficial parameters (the comparisons "
                   "harness's %s seed plus looked-up names, readwrite.py); the "
                   "official update streams replayed from event %d at %.0f events/s "
                   "over %d writer(s); the truth check is PlexariDB against its own "
                   "row path in one snapshot" % (args.seed_label, args.offset, args.rate, args.writers),
        rate=args.rate, writers=args.writers, offset=args.offset,
        duration_s=round(time.time() - t_start, 1), path=args.path,
        params=params, writer_tallies=wt,
        health_end=(lambda: health_row(cur))() if crashes is not None else None,
        server_crashes=crashes,
        mismatches=mismatches, sample_mismatches=sample_mismatches,
        final_mismatches=final_mismatches,
        truth_checked=truth_checked, truth_timeouts=truth_timeouts,
        read_timeout_s=READ_TIMEOUT_S[0], argv=sys.argv[1:],
        truth_feasibility=feasibility, final_state=final,
        truth_every=args.truth_every, truth_timeout_s=args.truth_timeout,
        summary=summarize(samples),
        samples=samples,
    )
    with open(args.out, "w") as f:
        json.dump(report, f, indent=1, default=str)
    print("report:", args.out, "samples:", len(samples),
          "mismatches:", "unchecked" if mismatches is None else mismatches,
          "truth_checked:", truth_checked, "truth_timeouts:", truth_timeouts)
    raise SystemExit(1 if mismatches else 0)


if __name__ == "__main__":
    main()
