# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""The Bolt server on several threads: a connection is its session's alone.

With --threads N the server runs its connections on N worker threads.  It
accepts every connection, decides whether it is admitted, and runs it as one
task; a task may move between threads, and what the tasks share is the pool
of PostgreSQL connections and the connection limits.  So:

- Sessions never share a PostgreSQL connection or a transaction: sixteen
  open transactions are sixteen backends, and each session reads back its
  own uncommitted row and no other.
- Every connection is counted (plexaridb_bolt_loop_connections_total).
- Clients that open and close beside sessions that stay never change what a
  staying session reads.
- A session whose PostgreSQL backend is ended gets its failure, and no other
  session gets an answer that is not its own.
- --max-connections and --max-conns-per-ip admit exactly their number from a
  burst, and a connection refused after it was counted (no PostgreSQL
  connection left for it) gives its place back.
- SIGTERM stops the server at once, with idle sessions open.
- --threads 1 is one thread; a count outside 0..64 is refused at startup.

The suite builds its own database in the dev container and starts its own
servers there, speaking Bolt by hand inside the container
(bolt_raw_client.py).

Run with:  PDB_CONTAINER=<container> python -m pytest tests/test_bolt_threads.py
"""
import json
import os
import subprocess
import sys
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner

CONTAINER = pdb_env.container()
DB = "w462threads"
# Another build of the server (`make bolt-tsan` gives ./plexaridb-bolt-tsan).
BOLT_BIN = pdb_env.bolt_bin()
LOOPS = 4
# name -> (port, flags)
SERVERS = {
    "main": (7801, f"--threads {LOOPS} --metrics-port 7802"),
    "total": (7803, f"--threads {LOOPS} --max-connections 8"),
    "per_ip": (7804, f"--threads {LOOPS} --max-conns-per-ip 5"),
    # No wait for a pool connection: the test counts fifty refusals, one
    # after another, and each would otherwise take the whole wait.
    "pool": (7805, f"--threads {LOOPS} --max-connections 6 --pool-min 0 --pool-max 2 --pool-wait-ms 0"),
    "term": (7806, f"--threads {LOOPS}"),
    "one": (7807, "--threads 1 --metrics-port 7808"),
}
MAIN_METRICS = 7802
ONE_METRICS = 7808


def _exec(cmd, timeout=60):
    return subprocess.run(["docker", "exec", CONTAINER, "bash", "-c", cmd],
                          capture_output=True, text=True, timeout=timeout)


def _psql(sql, db="postgres"):
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "psql", "-U", "postgres", "-d", db,
                          "-v", "ON_ERROR_STOP=1", "-qAt"],
                         input=sql, capture_output=True, text=True, timeout=120)
    assert out.returncode == 0, out.stderr
    return out.stdout


def _log(name):
    return f"/tmp/bolt_threads_{SERVERS[name][0]}.log"


def _pidfile(name):
    return f"/tmp/bolt_threads_{SERVERS[name][0]}.pid"


def _stop():
    for name in SERVERS:
        pidfile = _pidfile(name)
        _exec(f"[ -f {pidfile} ] && kill $(cat {pidfile}) 2>/dev/null; rm -f {pidfile}; exit 0")


def _start(name):
    port, flags = SERVERS[name]
    subprocess.run(
        ["docker", "exec", "-d", CONTAINER, "bash", "-c",
         # The server alone in the background, so $! is its PID.
         f"cd /plexaridb || exit 1; {BOLT_BIN} --bind-address 127.0.0.1 --port {port} "
         f"--pg-connstr 'host=/var/run/postgresql dbname={DB} user=postgres' {flags} "
         f"> {_log(name)} 2>&1 & echo $! > {_pidfile(name)}; wait"],
        capture_output=True, text=True, timeout=10)
    for _ in range(30):
        time.sleep(0.5)
        if "ready on bolt" in _exec(f"cat {_log(name)}").stdout:
            return
    pytest.fail(f"the {name} server did not start: " + _exec(f"cat {_log(name)}").stdout[-2000:])


@pytest.fixture(scope="module", autouse=True)
def thread_servers():
    _stop()
    _psql(f"DROP DATABASE IF EXISTS {DB} WITH (FORCE);\nCREATE DATABASE {DB};\n")
    _psql(f"""
SET client_min_messages = warning;
CREATE EXTENSION plexaridb;
ALTER DATABASE {DB} SET search_path = plexaridb, public, pg_catalog;
""", DB)
    for name in SERVERS:
        _start(name)
    yield
    _stop()
    time.sleep(0.5)
    _psql(f"DROP DATABASE IF EXISTS {DB} WITH (FORCE);\n")


def _client(script, *args, timeout=120):
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "python3", "-", *[str(a) for a in args]],
                         input=PRELUDE + script, capture_output=True, text=True, timeout=timeout)
    assert out.returncode == 0, out.stderr[-3000:]
    return json.loads(out.stdout.strip().splitlines()[-1])


def _loop_counts(metrics_port):
    text = _exec(f"curl -s http://127.0.0.1:{metrics_port}/metrics").stdout
    counts = {}
    for line in text.splitlines():
        if line.startswith("plexaridb_bolt_loop_connections_total{"):
            loop = line.split('loop="')[1].split('"')[0]
            counts[int(loop)] = int(line.rsplit(" ", 1)[1])
    return counts


# Runs inside the container, before each scenario below.
PRELUDE = r'''
import json, subprocess, sys, threading, time
sys.path.insert(0, "/plexaridb/drivers/python/tests")
from bolt_raw_client import Conn, RUN, PULL, BEGIN, RESET
HELLO, COMMIT, ROLLBACK = 0x01, 0x12, 0x13
port = int(sys.argv[1])

def connect(p=None):
    c = Conn(p or port, (4, 4))
    c.send(HELLO, {"user_agent": "threads-test/1", "scheme": "basic",
                   "principal": "neo4j", "credentials": "password"})
    r = c.reply()
    if r != "SUCCESS":
        raise ConnectionError(r)
    return c

def try_connect(p=None):
    try:
        return connect(p)
    except (ConnectionError, OSError):
        return None

def answers(c, n):
    """The next n replies that end a request, records with their values."""
    out, ends = [], 0
    while ends < n:
        r = c.reply(values=True)
        out.append(r)
        if not r.startswith("RECORD"):
            ends += 1
    return out

def run(c, query):
    c.send(RUN, query, {}, {})
    c.send(PULL, {"n": -1})
    return answers(c, 2)

def psql(db, sql):
    return subprocess.run(["psql", "-U", "postgres", "-d", db, "-qAt", "-c", sql],
                          capture_output=True, text=True, timeout=30).stdout.strip()

def in_threads(n, fn):
    """fn(i) on n threads started together; the results in order."""
    results = [None] * n
    gate = threading.Barrier(n)
    def body(i):
        gate.wait()
        try:
            results[i] = fn(i)
        except Exception as exc:
            results[i] = "raised " + type(exc).__name__ + ": " + str(exc)
    ts = [threading.Thread(target=body, args=(i,)) for i in range(n)]
    for t in ts: t.start()
    for t in ts: t.join()
    return results
'''


SESSIONS = r'''
db = sys.argv[2]
N = 16
conns = [connect() for _ in range(N)]
out = {"opened": [], "own": []}
for i, c in enumerate(conns):
    c.send(BEGIN, {})
    out["opened"].append(answers(c, 1) + run(c, "CREATE (:W462Own {k: %d})" % i))
out["backends"] = psql(db, "SELECT count(DISTINCT pid) || ' ' || count(DISTINCT backend_xid::text) "
                           "FROM pg_stat_activity WHERE datname = current_database() "
                           "AND state = 'idle in transaction'")
for i, c in enumerate(conns):
    out["own"].append(run(c, "MATCH (n:W462Own) RETURN n.k AS k"))
for i, c in enumerate(conns):
    c.send(COMMIT if i % 2 == 0 else ROLLBACK)
    out.setdefault("ended", []).append(answers(c, 1))
print(json.dumps(out))
'''


def test_sessions_on_different_loops_share_no_backend_and_no_transaction():
    before = _loop_counts(MAIN_METRICS)
    r = _client(SESSIONS, SERVERS["main"][0], DB)
    ok = "SUCCESS"
    assert r["opened"] == [[ok, ok, ok]] * 16, r["opened"]
    # Sixteen open transactions: sixteen backends, sixteen transaction ids.
    assert r["backends"] == "16 16", r["backends"]
    # Each session sees the row it wrote and none of the other fifteen.
    assert r["own"] == [[ok, f"RECORD:[{i}]", ok] for i in range(16)], r["own"]
    assert r["ended"] == [[ok]] * 16
    kept = _psql("SELECT string_agg(properties->>'k', ',' ORDER BY (properties->>'k')::int) "
                 "FROM plexaridb.pdb_nodes WHERE node_labels[1] = 'W462Own';", DB).strip()
    assert kept == "0,2,4,6,8,10,12,14", kept

    # Sixteen connections counted.  One scheduler runs every connection's task
    # on the server's worker threads, so the count is one figure (loop 0).
    after = _loop_counts(MAIN_METRICS)
    assert sum(after.values()) - sum(before.values()) == 16, (before, after)


CHURN = r'''
HOLDERS, CHURNERS, ROUNDS = 8, 32, 12
holders = [connect() for _ in range(HOLDERS)]
for i, c in enumerate(holders):
    c.send(BEGIN, {})
    assert answers(c, 1) == ["SUCCESS"]
    assert run(c, "CREATE (:W462Held {k: %d})" % i)[-1] == "SUCCESS"
stop = threading.Event()
wrong = []

def hold(i):
    c, n = holders[i], 0
    while not stop.is_set():
        got = run(c, "MATCH (n:W462Held) RETURN n.k AS k")
        if got != ["SUCCESS", "RECORD:[%d]" % i, "SUCCESS"]:
            wrong.append(["holder", i, got])
        n += 1
    return n

def churn(j):
    for r in range(ROUNDS):
        k = 1000 + j * 100 + r
        c = connect()
        c.send(BEGIN, {})
        answers(c, 1)
        run(c, "CREATE (:W462Held {k: %d})" % k)
        got = run(c, "MATCH (n:W462Held) RETURN n.k AS k")
        if got != ["SUCCESS", "RECORD:[%d]" % k, "SUCCESS"]:
            wrong.append(["churner", k, got])
        if r % 2:
            c.send(ROLLBACK)
            answers(c, 1)
        c.s.close()               # half leave with the transaction open
    return ROUNDS

hold_threads = [threading.Thread(target=hold, args=(i,)) for i in range(HOLDERS)]
for t in hold_threads: t.start()
done = in_threads(CHURNERS, churn)
stop.set()
for t in hold_threads: t.join()
for c in holders:
    c.send(ROLLBACK)
    answers(c, 1)
print(json.dumps({"wrong": wrong[:5], "wrong_n": len(wrong), "churned": done}))
'''


def test_connections_opening_and_closing_never_reach_another_session():
    r = _client(CHURN, SERVERS["main"][0], timeout=300)
    assert r["wrong_n"] == 0, r["wrong"]
    assert r["churned"] == [12] * 32, r["churned"]
    left = _psql("SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_labels[1] = 'W462Held';",
                 DB).strip()
    assert left == "0", left


TERMINATED = r'''
db = sys.argv[2]
victim = connect()
victim.send(BEGIN, {})
answers(victim, 1)
run(victim, "CREATE (:W462Victim {k: 1})")
stop = threading.Event()
wrong = []

def beside(j):
    n = 0
    while not stop.is_set():
        c = connect()
        for r in range(5):
            v = j * 1000 + n
            got = run(c, "RETURN %d AS x" % v)
            if got != ["SUCCESS", "RECORD:[%d]" % v, "SUCCESS"]:
                wrong.append([j, v, got])
            n += 1
        c.s.close()
    return n

ts = [threading.Thread(target=beside, args=(j,)) for j in range(8)]
for t in ts: t.start()
time.sleep(0.3)
killed = psql(db, "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity "
                  "WHERE datname = current_database() AND state = 'idle in transaction'")
time.sleep(1.0)
try:
    victim.send(RUN, "RETURN 1 AS x", {}, {})
    victim.send(PULL, {"n": -1})
    after = answers(victim, 1)[-1]
except (ConnectionError, OSError):
    after = "CLOSED"
stop.set()
for t in ts: t.join()
print(json.dumps({"killed": killed, "victim": after, "wrong": wrong[:5], "wrong_n": len(wrong)}))
'''


def test_a_session_whose_backend_ends_fails_alone():
    r = _client(TERMINATED, SERVERS["main"][0], DB, timeout=120)
    assert r["killed"] == "1", r
    assert r["victim"] == "CLOSED" or r["victim"].startswith("FAILURE"), r
    assert r["wrong_n"] == 0, r["wrong"]
    assert _psql("SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_labels[1] = 'W462Victim';",
                 DB).strip() == "0"


BURST = r'''
attempts = int(sys.argv[2])
held = in_threads(attempts, lambda i: try_connect())
out = {"admitted": sum(1 for c in held if c is not None and not isinstance(c, str)),
       "raised": [c for c in held if isinstance(c, str)][:3]}
# The admitted ones work, and their places come back when they leave.
out["served"] = sum(1 for c in held if c is not None and not isinstance(c, str)
                    and run(c, "RETURN 1 AS x")[-1] == "SUCCESS")
for c in held:
    if c is not None and not isinstance(c, str):
        c.s.close()
again = 0
deadline = time.time() + 5
while time.time() < deadline:
    cs = [try_connect() for _ in range(out["admitted"])]
    again = sum(1 for c in cs if c is not None)
    for c in cs:
        if c is not None:
            c.s.close()
    if again == out["admitted"]:
        break
    time.sleep(0.2)
out["again"] = again
print(json.dumps(out))
'''


@pytest.mark.parametrize("server,limit", [("total", 8), ("per_ip", 5)])
def test_a_burst_is_admitted_up_to_the_limit(server, limit):
    r = _client(BURST, SERVERS[server][0], 32)
    assert r["raised"] == [], r
    assert r["admitted"] == limit, r
    assert r["served"] == limit, r
    assert r["again"] == limit, r


POOL = r'''
first = [connect(), connect()]
refused = sum(1 for _ in range(50) if try_connect() is None)
for c in first:
    c.s.close()
again = 0
deadline = time.time() + 5
while time.time() < deadline:
    cs = [try_connect() for _ in range(2)]
    again = sum(1 for c in cs if c is not None)
    served = sum(1 for c in cs if c is not None and run(c, "RETURN 1 AS x")[-1] == "SUCCESS")
    for c in cs:
        if c is not None:
            c.s.close()
    if again == 2:
        break
    time.sleep(0.2)
print(json.dumps({"refused": refused, "again": again, "served": served}))
'''


def test_a_connection_refused_after_admission_gives_its_place_back():
    """Two PostgreSQL connections and six places: fifty connections admitted
    and then refused for want of a PostgreSQL connection would use the six
    places eight times over if a refusal kept its place."""
    r = _client(POOL, SERVERS["pool"][0])
    assert r == {"refused": 50, "again": 2, "served": 2}, r


TERM = r'''
pidfile = sys.argv[2]
conns = [connect() for _ in range(8)]        # two idle sessions a loop
pid = int(open(pidfile).read())
import os, signal
t0 = time.monotonic()
os.kill(pid, signal.SIGTERM)
gone = None
while time.monotonic() - t0 < 5:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        gone = time.monotonic() - t0
        break
    try:
        if open("/proc/%d/stat" % pid).read().split()[2] == "Z":
            gone = time.monotonic() - t0
            break
    except OSError:
        gone = time.monotonic() - t0
        break
    time.sleep(0.02)
print(json.dumps({"gone_s": gone}))
'''


def test_sigterm_stops_every_loop():
    r = _client(TERM, SERVERS["term"][0], _pidfile("term"))
    assert r["gone_s"] is not None and r["gone_s"] < 2.0, r
    assert "PlexariDB Bolt Server stopped." in _exec(f"cat {_log('term')}").stdout


ONE = r'''
conns = [connect() for _ in range(6)]
print(json.dumps({"served": [run(c, "RETURN %d AS x" % i) for i, c in enumerate(conns)]}))
'''


def test_one_thread_is_one_loop():
    r = _client(ONE, SERVERS["one"][0])
    assert r["served"] == [["SUCCESS", f"RECORD:[{i}]", "SUCCESS"] for i in range(6)]
    counts = _loop_counts(ONE_METRICS)
    assert list(counts) == [0] and counts[0] >= 6, counts
    assert "Event loops: 1" in _exec(f"cat {_log('one')}").stdout


def test_a_thread_count_out_of_range_is_refused():
    out = _exec(f"cd /plexaridb && timeout 10 {BOLT_BIN} --bind-address 127.0.0.1 --port 7809 "
                f"--pg-connstr 'host=/var/run/postgresql dbname={DB} user=postgres' --threads 65 2>&1; "
                "echo \"exit=$?\"")
    assert "--threads must be between 0 and 64" in out.stdout, out.stdout[-1500:]
    assert "exit=1" in out.stdout, out.stdout[-300:]
