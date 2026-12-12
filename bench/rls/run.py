# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""Times graph reads with row security on, against the same reads as a
superuser, on a loaded LDBC SNB database.

Run setup.sql first and rebuild the graph store with row security on; run
cleanup.sql after.  Each pass opens one session, applies its settings (a role,
a label scope, or the store's row filter off so reads take their SQL form) and
times the same reads: one hop, two hops and a walk of one to three hops from
fixed Person anchors; a whole-graph count of two labels; and PageRank.

The server must run in a Docker container (--container, default
plexaridb-bench): the watchdog reads its backends' memory there, and the run
stops at the start when it cannot.  Every query runs under the watchdog.  A query whose backends hold more than
--mem-cap-gb of anonymous memory, or that leaves the host short of memory, is
cancelled and recorded as stopped rather than left to exhaust the machine.

    python3 bench/rls/run.py --container NAME --out rls.json [--pass NAME]
"""
import argparse
import json
import statistics
import subprocess
import threading
import time

import psycopg2
import psycopg2.extensions

HOP_S, WHOLE_S, PR_S = 600, 3600, 5400

# Persons with a range of degrees on the real SF100 data.
ANCHORS = [12932, 29214, 14796, 13086, 7944]

# name: (query, anchors used, warm-up run first)
HOPS = {
    'one hop': ("SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b) "
                "WHERE id(a) = {x} RETURN b')", 5, True),
    'two hops': ("SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->()-[:KNOWS]->(c) "
                 "WHERE id(a) = {x} RETURN DISTINCT c')", 5, True),
    'walk *1..3': ("SELECT count(*) FROM pdb_cypher('MATCH (a:Person)-[:KNOWS*1..3]->(c) "
                   "WHERE id(a) = {x} RETURN DISTINCT c')", 3, False),
}
# Whole-graph counts return the count itself, so a pass that sees fewer rows shows it.
WHOLE = {
    'count Person': "SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN count(n)')",
    'count Comment': "SELECT * FROM pdb_cypher('MATCH (n:Comment) RETURN count(n)')",
}
PAGERANK = 'SELECT count(*) FROM pdb_pagerank(0.85, 20, 10)'
# Whole-graph algorithms beside PageRank, run where PageRank runs (--algorithms):
# each answers a restricted caller from the store over what its policies
# admit, as PageRank does.  The cheap ones at this size: closeness from every
# source and label propagation over a list of every node are left out.
ALGORITHMS = {
    'connected components': 'SELECT pdb_component_count()',
    'betweenness, 8 sources': 'SELECT count(*) FROM pdb_betweenness_centrality(10, 8)',
    'global clustering': 'SELECT pdb_global_clustering_coefficient(true)',
    'k-core 2': "SELECT count(*) FROM pdb_k_core(2, NULL, 'both')",
    'triangles K': "SELECT pdb_triangle_count_typed('K', true)",
    'average degree': 'SELECT pdb_avg_degree()',
}

ROLE = ['SET ROLE rls_bench_reader']
# name: (session settings, whole-graph counts to run, run PageRank)
PASSES = {
    'superuser': ([], list(WHOLE), True),
    'role, policies, no scope': (ROLE, list(WHOLE), True),
    'role, policies, allowed_labels = Person':
        (["SET plexaridb.allowed_labels = 'Person'"] + ROLE, list(WHOLE), True),
    'role, policies, no scope, SQL form':
        (['SET plexaridb.store_row_filter = off'] + ROLE, ['count Person'], False),
}


def log(*a):
    print(time.strftime('%H:%M:%S'), *a, flush=True)


def host_available_gb():
    for line in open('/proc/meminfo'):
        if line.startswith('MemAvailable'):
            return int(line.split()[1]) / 1024 / 1024
    return 0.0


class Watch(threading.Thread):
    """Cancels a session's query past the memory limits and remembers the
    highest anonymous memory its backends (leader and workers) held."""

    def __init__(self, args, leader):
        super().__init__(daemon=True)
        self.args, self.leader = args, leader
        self.stop_ev, self.peak, self.tripped = threading.Event(), 0.0, None

    def anon_gb(self, cur):
        cur.execute('SELECT pid FROM pg_stat_activity WHERE pid = %s OR leader_pid = %s',
                    (self.leader, self.leader))
        files = ' '.join(f'/proc/{r[0]}/status' for r in cur.fetchall())
        res = subprocess.run(['docker', 'exec', self.args.container, 'sh', '-c',
                              f'grep -h RssAnon {files} 2>/dev/null'],
                             capture_output=True, text=True)
        # grep exits 1 when the backends have just ended; docker's own
        # failures (no such container, no daemon) exit 125 and above.
        if res.returncode >= 125:
            raise RuntimeError(f'cannot read backend memory: {res.stderr.strip()}')
        out = res.stdout
        return sum(int(line.split()[1]) for line in out.splitlines()) / 1024 / 1024

    def run(self):
        try:
            self.watch()
        except Exception as e:
            # A watchdog that cannot read memory must not let the query run
            # unwatched: cancel it and say why.
            self.tripped = f'watchdog failed: {e}'
            log('WATCHDOG', self.tripped)
            conn = connect(self.args)
            conn.cursor().execute('SELECT pg_cancel_backend(%s)', (self.leader,))
            conn.close()

    def watch(self):
        conn = connect(self.args)
        cur = conn.cursor()
        cancelled = None
        while not self.stop_ev.wait(3):
            gb = self.anon_gb(cur)
            self.peak = max(self.peak, gb)
            avail = host_available_gb()
            if cancelled is None and (gb > self.args.mem_cap_gb or avail < self.args.host_floor_gb):
                self.tripped = f'cancelled at {gb:.1f} GB anon, host {avail:.0f} GB available'
                log('WATCHDOG', self.tripped)
                cur.execute('SELECT pg_cancel_backend(%s)', (self.leader,))
                cancelled = time.time()
            elif cancelled is not None and time.time() - cancelled > 120:
                log('WATCHDOG terminate')
                cur.execute('SELECT pg_terminate_backend(%s)', (self.leader,))
                cancelled = time.time()
        conn.close()


def connect(args):
    conn = psycopg2.connect(host=args.host, port=args.port, user=args.user,
                            password=args.password, dbname=args.dbname)
    conn.autocommit = True
    return conn


def timed(args, conn, sql, limit_s, value=False):
    """One timed run.  `rows` is the query's first column: a row count for
    the hop and PageRank queries, the count itself for the label counts."""
    cur = conn.cursor()
    cur.execute('SELECT pg_backend_pid()')
    pid = cur.fetchone()[0]
    cur.execute(f"SET statement_timeout = '{limit_s}s'")
    watch = Watch(args, pid)
    watch.start()
    t = time.perf_counter()
    try:
        cur.execute(sql)
        first = cur.fetchone()[0]
        out = {'ms': round((time.perf_counter() - t) * 1000, 2),
               'peak_anon_gb': round(watch.peak, 1)}
        out['value' if value else 'rows'] = str(first) if value else first
        return out
    except psycopg2.extensions.QueryCanceledError:
        return {'stopped': watch.tripped or f'timed out at {limit_s}s',
                'after_s': round(time.perf_counter() - t), 'peak_anon_gb': round(watch.peak, 1)}
    except psycopg2.Error as e:
        return {'error': (e.pgcode, str(e).split('\n')[0][:140]),
                'after_s': round(time.perf_counter() - t)}
    finally:
        watch.stop_ev.set()
        watch.join(10)


def run_pass(args, record, name):
    settings, whole, pagerank = PASSES[name]
    p = record['passes'].setdefault(name, {})
    conn = connect(args)
    cur = conn.cursor()
    cur.execute('SET search_path = plexaridb, public, pg_catalog')
    for s in settings:
        cur.execute(s)
    # --repeat R times each anchor R times after --warmups runs of it, the
    # steady state of a pooled session (kept plans past PostgreSQL's custom
    # plans, the filter's kept sub-select plans); the median is then over
    # the anchors' own medians.  The default, one warm-up and one run, is
    # the method of the records made before the option.
    repeat = max(1, getattr(args, 'repeat', 1))
    warmups = getattr(args, 'warmups', 1)
    for k, (q, n, warm) in HOPS.items():
        runs = []
        medians = []
        for x in ANCHORS[:n]:
            sql = q.format(x=x)
            if warm:
                for _ in range(warmups if repeat > 1 else 1):
                    timed(args, conn, sql, HOP_S)
            mine = [timed(args, conn, sql, HOP_S) for _ in range(repeat if warm else 1)]
            runs += mine
            ok_x = [r['ms'] for r in mine if 'ms' in r]
            if ok_x:
                medians.append(statistics.median(ok_x))
            if len(ok_x) < len(mine):
                break
        ok = medians if repeat > 1 else [r['ms'] for r in runs if 'ms' in r]
        p[k] = {'median_ms': round(statistics.median(ok), 3) if ok else None, 'runs': runs}
        if repeat > 1:
            p[k]['anchor_medians_ms'] = [round(m, 3) for m in medians]
        log(name, k, p[k]['median_ms'], [r.get('rows') for r in runs])
        save(args, record)
    for k in whole:
        # Three runs when the first is quick; the first run maps the store.
        runs = [timed(args, conn, WHOLE[k], WHOLE_S, value=True)]
        if 'ms' in runs[0] and runs[0]['ms'] < 120000:
            runs += [timed(args, conn, WHOLE[k], WHOLE_S, value=True) for _ in range(2)]
        p[k] = runs
        log(name, k, [r.get('ms', r.get('stopped', r.get('error'))) for r in runs])
        save(args, record)
    if pagerank:
        p['pagerank'] = [timed(args, conn, PAGERANK, PR_S)]
        log(name, 'pagerank', p['pagerank'])
        save(args, record)
        for k, q in (ALGORITHMS.items() if getattr(args, 'algorithms', False) else ()):
            p[k] = [timed(args, conn, q, PR_S, value=True)]
            log(name, k, p[k])
            save(args, record)
    conn.close()


def save(args, record):
    with open(args.out, 'w') as f:
        json.dump(record, f, indent=1)


def check_server(args, record):
    """Stops the run unless the watchdog can read the server's backends, and
    records the server's build and the store's health."""
    # The watchdog reads backend memory inside the server's container, so a
    # run whose container cannot be reached stops here rather than running
    # every query without its memory limits.
    res = subprocess.run(
        ['docker', 'exec', args.container, 'sh', '-c', 'md5sum $(pg_config --pkglibdir)/plexaridb.so'],
        capture_output=True, text=True)
    if res.returncode != 0 or not res.stdout.strip():
        raise SystemExit(f'run.py: cannot read the server in container {args.container!r} '
                         f'(--container names it): {res.stderr.strip()}')
    record['so_md5'] = res.stdout.split(' ')[0]
    conn = connect(args)
    cur = conn.cursor()
    cur.execute('SELECT * FROM plexaridb.pdb_graph_store_health()')
    record['store'] = str(cur.fetchone())
    # The container must be the server this connection reached, or every
    # memory read would find nothing and count as zero.  Process ids repeat
    # across containers, so the backend is matched by its pid and by the
    # client port it names in its process title, which the server reports
    # as this session's.
    cur.execute('SELECT pg_backend_pid(), inet_client_port()')
    pid, port = cur.fetchone()
    res = subprocess.run(['docker', 'exec', args.container, 'sh', '-c',
                          f"tr '\\0' ' ' < /proc/{pid}/cmdline"],
                         capture_output=True, text=True)
    if res.returncode != 0 or not res.stdout.startswith('postgres') or f'({port})' not in res.stdout:
        raise SystemExit(f'run.py: backend {pid} of {args.host}:{args.port} is not this session\'s '
                         f'backend in container {args.container!r}; --container must name the '
                         'server --host and --port reach')
    conn.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--out', required=True)
    ap.add_argument('--pass', dest='only', choices=list(PASSES))
    ap.add_argument('--host', default='localhost')
    ap.add_argument('--port', type=int, default=5434)
    ap.add_argument('--user', default='postgres')
    ap.add_argument('--password', default='postgres')
    ap.add_argument('--dbname', default='plexaridb')
    ap.add_argument('--container', default='plexaridb-bench',
                    help='the database container, read for backend memory')
    ap.add_argument('--repeat', type=int, default=1,
                    help='timed runs per anchor after the warm-ups (steady state)')
    ap.add_argument('--warmups', type=int, default=5,
                    help='warm-up runs per anchor when --repeat is above 1')
    ap.add_argument('--mem-cap-gb', type=float, default=80)
    ap.add_argument('--host-floor-gb', type=float, default=40)
    args = ap.parse_args()

    record = {'started': time.strftime('%Y-%m-%d %H:%M:%S'), 'mem_cap_gb': args.mem_cap_gb,
              'method': {'repeat': args.repeat, 'warmups': args.warmups if args.repeat > 1 else 1},
              'anchors': ANCHORS, 'passes': {}}
    check_server(args, record)
    for name in PASSES:
        if args.only in (None, name):
            run_pass(args, record, name)
    record['finished'] = time.strftime('%Y-%m-%d %H:%M:%S')
    save(args, record)
    log('done')


if __name__ == '__main__':
    main()
