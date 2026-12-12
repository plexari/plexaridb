# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""A Bolt connection's COMMIT holds that connection alone.

A connection is served by one event loop, with others.  A COMMIT waits for its
flush to disk; a loop that waited on it would serve no other client, and
writes over Bolt would run one commit at a time however many clients sent
them.  So BEGIN, COMMIT and ROLLBACK go to PostgreSQL without waiting, as RUN
does, and the loop reads nothing more from that client until the reply.

The suite builds its own database in the dev container, where a deferred
trigger on pdb_nodes holds a commit for two seconds (label W459Slow) or
refuses it (W459Fail), and starts its own servers there, one with a one-second
idle timeout that a commit held four seconds (W459Slower) outlasts.  It speaks Bolt by
hand inside the container (bolt_raw_client.py):

- BEGIN, RUN and PULL sent together are answered in order, then COMMIT;
  and a ROLLBACK keeps nothing.
- While one client's COMMIT is held, another client's whole transaction is
  answered at once, and the held one then commits.
- A COMMIT its deferred check refuses answers FAILURE, and the connection
  works again after RESET.
- A connection waiting on its COMMIT is not idle: idle eviction leaves it,
  and its reply arrives.

The server reads a client's input ahead of parsing it, one read for all the
socket holds, and keeps each connection's PostgreSQL socket watched from its
first statement to its close.  So:

- A whole transaction's opening in one segment, a message cut across
  segments at any byte, and one larger than the read-ahead buffer are each
  answered as if sent a message at a time.
- What a client sends behind a held COMMIT -- a little, or more than the
  buffer holds -- is answered after it, in order.
- More messages in one segment than one turn of the loop answers are all
  answered.
- A client that leaves with its statement in flight takes nothing from the
  next client given its PostgreSQL session.
- A transaction sent as drivers send it costs the server two reads of the
  client's socket and three writes to it
  (plexaridb_bolt_socket_reads_total, _writes_total), not one a chunk header, body, end
  marker and reply.

Every test runs twice, against servers of one event loop and of four
(--threads): what holds for a connection holds whichever loop serves it.

Run with:  PDB_CONTAINER=<container> python -m pytest tests/test_bolt_commit_concurrency.py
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
BOLT_BIN = pdb_env.bolt_bin()
DB = "w459commit"
BOLT_PORT = 7794
LOG = "/tmp/bolt_commit_7794.log"
PIDFILE = "/tmp/bolt_commit_7794.pid"
# A second server whose idle timeout is shorter than the held commit.
METRICS_PORT = 7796
IDLE_PORT = 7795
IDLE_LOG = "/tmp/bolt_commit_7795.log"
IDLE_PIDFILE = "/tmp/bolt_commit_7795.pid"
HOLD_S = 2.0


def _exec(cmd, timeout=60):
    return subprocess.run(["docker", "exec", CONTAINER, "bash", "-c", cmd],
                          capture_output=True, text=True, timeout=timeout)


def _psql(sql, db="postgres"):
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "psql", "-U", "postgres", "-d", db,
                          "-v", "ON_ERROR_STOP=1", "-qAt"],
                         input=sql, capture_output=True, text=True, timeout=120)
    assert out.returncode == 0, out.stderr
    return out.stdout


def _stop():
    for pidfile in (PIDFILE, IDLE_PIDFILE):
        _exec(f"[ -f {pidfile} ] && kill $(cat {pidfile}) 2>/dev/null; rm -f {pidfile}; exit 0")


def _start(port, extra, log, pidfile):
    subprocess.run(
        ["docker", "exec", "-d", CONTAINER, "bash", "-c",
         # The server alone in the background, so $! is its PID: the
         # listener sets SO_REUSEPORT, and a server left running from an
         # earlier run would share the port and take some of the clients.
         f"cd /plexaridb || exit 1; {BOLT_BIN} --bind-address 127.0.0.1 --port {port} "
         f"--pg-connstr 'host=/var/run/postgresql dbname={DB} user=postgres' {extra} "
         f"> {log} 2>&1 & echo $! > {pidfile}; wait"],
        capture_output=True, text=True, timeout=10)
    for _ in range(30):
        time.sleep(0.5)
        if "ready on bolt" in _exec(f"cat {log}").stdout:
            return
    pytest.fail("a commit-test server did not start: " + _exec(f"cat {log}").stdout[-2000:])


@pytest.fixture(scope="module", autouse=True, params=[1, 4],
                ids=["one-loop", "four-loops"])
def commit_server(request):
    _stop()
    _psql(f"DROP DATABASE IF EXISTS {DB} WITH (FORCE);\nCREATE DATABASE {DB};\n")
    _psql(f"""
SET client_min_messages = warning;
CREATE EXTENSION plexaridb;
ALTER DATABASE {DB} SET search_path = plexaridb, public, pg_catalog;
CREATE FUNCTION public.w459_at_commit() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.node_labels @> ARRAY['W459Slow'] THEN PERFORM pg_sleep({HOLD_S}); END IF;
    IF NEW.node_labels @> ARRAY['W459Slower'] THEN PERFORM pg_sleep({2 * HOLD_S}); END IF;
    IF NEW.node_labels @> ARRAY['W459Fail'] THEN RAISE EXCEPTION 'w459: refused at commit'; END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER w459_at_commit AFTER INSERT ON plexaridb.pdb_nodes
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.w459_at_commit();
""", DB)
    threads = f"--threads {request.param}"
    _start(BOLT_PORT, f"{threads} --metrics-port {METRICS_PORT}", LOG, PIDFILE)
    _start(IDLE_PORT, f"{threads} --client-idle-timeout 1", IDLE_LOG, IDLE_PIDFILE)
    yield
    _stop()
    time.sleep(0.5)
    _psql(f"DROP DATABASE IF EXISTS {DB} WITH (FORCE);\n")


# Runs inside the container: the raw client from this directory, two
# connections, one JSON line of what each step answered and how long it took.
CLIENT = r'''
import json, sys, time
sys.path.insert(0, "/plexaridb/drivers/python/tests")
from bolt_raw_client import Conn, RUN, PULL, BEGIN, RESET
HELLO, COMMIT, ROLLBACK = 0x01, 0x12, 0x13
port = int(sys.argv[1])

def connect():
    c = Conn(port, (4, 4))
    c.send(HELLO, {"user_agent": "commit-test/1", "scheme": "basic",
                   "principal": "neo4j", "credentials": "password"})
    assert c.reply() == "SUCCESS"
    return c

def replies(c, n):
    out = []
    while len(out) < n:
        r = c.reply()
        if r != "RECORD":
            out.append(r)
    return out

def tx(c, query, end=COMMIT):
    # As drivers send them: BEGIN, RUN and PULL together, so the RUN and PULL
    # wait behind the BEGIN; COMMIT once the records are read.
    c.send(BEGIN, {})
    c.send(RUN, query, {}, {})
    c.send(PULL, {"n": -1})
    out = replies(c, 3)
    c.send(end)
    return out + replies(c, 1)

a, b = connect(), connect()
out = {}
out["pipelined"] = tx(b, "CREATE (:W459Fast {k: 0})")
out["rollback"] = tx(b, "CREATE (:W459Gone {k: 0})", ROLLBACK)

a.send(BEGIN, {})
a.send(RUN, "CREATE (:W459Slow {k: 1})", {}, {})
a.send(PULL, {"n": -1})
out["held_open"] = replies(a, 3)
t0 = time.monotonic()
a.send(COMMIT)
time.sleep(0.3)                     # the held COMMIT reaches the server first
t1 = time.monotonic()
out["beside"] = tx(b, "CREATE (:W459Fast {k: 1})")
out["beside_s"] = time.monotonic() - t1
out["held_commit"] = replies(a, 1)
out["held_s"] = time.monotonic() - t0

out["refused"] = tx(b, "CREATE (:W459Fail {k: 1})")
b.send(RESET)
out["reset"] = replies(b, 1)
out["after_reset"] = tx(b, "CREATE (:W459Fast {k: 2})")
print(json.dumps(out))
'''


def test_commit_holds_only_its_connection():
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "python3", "-", str(BOLT_PORT)],
                         input=CLIENT, capture_output=True, text=True, timeout=60)
    assert out.returncode == 0, out.stderr
    r = json.loads(out.stdout.strip().splitlines()[-1])
    ok4 = ["SUCCESS"] * 4

    assert r["pipelined"] == ok4
    assert r["rollback"] == ok4
    assert r["held_open"] == ["SUCCESS"] * 3
    # The other client's whole transaction, answered while the COMMIT is held.
    assert r["beside"] == ok4
    assert r["beside_s"] < HOLD_S / 2, r
    # The held COMMIT answered once its trigger let it, and committed.
    assert r["held_commit"] == ["SUCCESS"]
    assert r["held_s"] >= HOLD_S, r
    assert r["refused"] == ["SUCCESS"] * 3 + ["FAILURE:Neo.DatabaseError.Transaction.TransactionCommitFailed"]
    assert r["reset"] == ["SUCCESS"]
    assert r["after_reset"] == ok4

    rows = _psql("SELECT string_agg(node_labels[1] || ':' || (properties->>'k'), ',' "
                 "ORDER BY node_labels[1], properties->>'k') "
                 "FROM plexaridb.pdb_nodes WHERE node_labels[1] IN "
                 "('W459Fast', 'W459Slow', 'W459Gone', 'W459Fail');", DB).strip()
    assert rows == "W459Fast:0,W459Fast:1,W459Fast:2,W459Slow:1", rows


# Runs inside the container: one client's COMMIT held past the server's idle
# timeout, nothing else on the server, then a fresh connection.
IDLE_CLIENT = CLIENT.split("a, b = connect(), connect()")[0] + r'''
a = connect()
a.send(BEGIN, {})
a.send(RUN, "CREATE (:W459Slower {k: 3})", {}, {})
a.send(PULL, {"n": -1})
out = {"held_open": replies(a, 3)}
a.send(COMMIT)
try:
    out["held_commit"] = replies(a, 1)
except (ConnectionError, OSError):
    out["held_commit"] = ["CLOSED"]
c = connect()
c.send(RUN, "RETURN 1 AS x", {}, {})
c.send(PULL, {"n": -1})
out["after"] = replies(c, 2)
print(json.dumps(out))
'''


def test_a_held_commit_is_not_idle():
    """A connection waiting on its COMMIT sends nothing, and is not idle: the
    server's idle eviction leaves it, and its reply arrives.  Freed there, its
    PostgreSQL socket would still name it when the reply came."""
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "python3", "-", str(IDLE_PORT)],
                         input=IDLE_CLIENT, capture_output=True, text=True, timeout=60)
    assert out.returncode == 0, out.stderr
    r = json.loads(out.stdout.strip().splitlines()[-1])
    assert r == {"held_open": ["SUCCESS"] * 3, "held_commit": ["SUCCESS"],
                 "after": ["SUCCESS", "SUCCESS"]}, r
    rows = _psql("SELECT count(*) FROM plexaridb.pdb_nodes "
                 "WHERE node_labels[1] = 'W459Slower' AND properties->>'k' = '3';", DB).strip()
    assert rows == "1", rows


# Runs inside the container: what the server makes of input that does not
# arrive a message at a time.
INPUT_CLIENT = CLIENT.split("a, b = connect(), connect()")[0] + r"""
import socket, struct
from bolt_raw_client import pack

def frame(sig, *fields):
    body = bytes([0xB0 | len(fields), sig]) + b"".join(pack(f) for f in fields)
    return struct.pack(">H", len(body)) + body + b"\x00\x00"

def answers(c, n):
    # n replies other than records, and the records' values between them
    out = []
    left = n
    while left:
        r = c.reply(values=True)
        out.append(r)
        if not r.startswith("RECORD"):
            left -= 1
    return out

out = {}
c = connect()
c.s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

# BEGIN, RUN and PULL in one segment, then COMMIT.
c.s.sendall(frame(BEGIN, {}) + frame(RUN, "CREATE (:W462In {k: 1}) RETURN 7 AS x", {}, {})
            + frame(PULL, {"n": -1}))
out["one_segment"] = answers(c, 3)
c.send(COMMIT)
out["one_segment"] += answers(c, 1)

# RUN and PULL cut inside the first chunk header, inside the body, and
# between the PULL's body and its end marker.
wire = frame(RUN, "RETURN 8 AS x", {}, {}) + frame(PULL, {"n": -1})
for part in (wire[:1], wire[1:9], wire[9:-2], wire[-2:]):
    c.s.sendall(part)
out["cut"] = answers(c, 2)

# A message larger than the buffer the server reads ahead into.
big = "x" * 40000
c.s.sendall(frame(RUN, "RETURN size($p) AS n", {"p": big}, {}) + frame(PULL, {"n": -1}))
out["large"] = answers(c, 2)

# Behind a held COMMIT: a statement sent while it is in flight.
def hold(c, k):
    c.s.sendall(frame(BEGIN, {}) + frame(RUN, "CREATE (:W459Slow {k: %d})" % k, {}, {})
                + frame(PULL, {"n": -1}))
    assert answers(c, 3) == ["SUCCESS"] * 3
    c.send(COMMIT)
    time.sleep(0.3)

t0 = time.monotonic()
hold(c, 20)
c.s.sendall(frame(RUN, "RETURN 9 AS x", {}, {}) + frame(PULL, {"n": -1}))
out["behind_commit"] = answers(c, 3)
out["behind_commit_s"] = time.monotonic() - t0

# ... and more than the buffer holds, so the server stops reading it.
hold(c, 21)
c.s.sendall(frame(RUN, "RETURN size($p) AS n", {"p": big}, {}) + frame(PULL, {"n": -1}))
out["behind_commit_large"] = answers(c, 3)

# The same segment as the COMMIT itself.
c.s.sendall(frame(BEGIN, {}) + frame(RUN, "CREATE (:W462In {k: 2})", {}, {})
            + frame(PULL, {"n": -1}))
assert answers(c, 3) == ["SUCCESS"] * 3
c.s.sendall(frame(COMMIT) + frame(RUN, "RETURN 11 AS x", {}, {}) + frame(PULL, {"n": -1}))
out["with_commit"] = answers(c, 3)

# More messages in one segment than one turn answers: after a failed RUN
# each PULL is IGNORED, and the RESET behind them is reached.
c.send(RUN, "RETURN (", {}, {})
out["failed"] = answers(c, 1)
c.s.sendall(frame(PULL, {"n": -1}) * 300 + frame(RESET))
many = answers(c, 301)
out["many_ignored"] = many.count("IGNORED")
out["many_last"] = many[-1]
c.send(RUN, "RETURN 12 AS x", {}, {})
c.send(PULL, {"n": -1})
out["after_many"] = answers(c, 2)

# What fifty transactions cost in calls on the client's socket.
import urllib.request

def socket_calls():
    text = urllib.request.urlopen("http://127.0.0.1:%d/metrics" % int(sys.argv[2]), timeout=5).read().decode()
    calls = {}
    for line in text.splitlines():
        for call in ("read", "write"):
            if line.startswith("plexaridb_bolt_socket_%ss_total{" % call):
                calls[call] = int(line.rsplit(" ", 1)[1])
    return calls

before = socket_calls()
for k in range(50):
    c.s.sendall(frame(BEGIN, {}) + frame(RUN, "MATCH (n:W462In {k: 1}) SET n.v = %d" % k, {}, {})
                + frame(PULL, {"n": -1}))
    assert answers(c, 3) == ["SUCCESS"] * 3
    c.send(COMMIT)
    assert answers(c, 1) == ["SUCCESS"]
after = socket_calls()
out["reads_per_50"] = after["read"] - before["read"]
out["writes_per_50"] = after["write"] - before["write"]

# A client that leaves with its statement in flight, eight times over so
# that the pool hands those sessions out again.
for k in range(8):
    d = connect()
    d.s.sendall(frame(RUN, "CREATE (:W459Slow {k: %d})" % (30 + k), {}, {}) + frame(PULL, {"n": -1}))
    time.sleep(0.05)
    d.s.close()
    e = connect()
    e.s.sendall(frame(BEGIN, {}) + frame(RUN, "CREATE (:W462In {k: %d}) RETURN 13 AS x" % (30 + k), {}, {})
                + frame(PULL, {"n": -1}))
    r = answers(e, 3)
    e.send(COMMIT)
    r += answers(e, 1)
    out.setdefault("after_leaver", []).append(r)
    e.s.close()

# A session PostgreSQL ends under a held COMMIT: libpq closes its socket,
# and the next sockets the server opens take that number.  They are served
# as themselves, while the loser is still connected and after it left.
import subprocess
f = connect()
hold(f, 50)
killed = subprocess.run(
    ["psql", "-U", "postgres", "-d", sys.argv[3], "-Atc",
     "SELECT count(*) FROM (SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
     "WHERE datname = current_database() AND wait_event = 'PgSleep') t"],
    capture_output=True, text=True, timeout=30).stdout.strip()
out["killed"] = int(killed or 0)
time.sleep(0.3)
def fresh(k):
    g = connect()
    g.s.settimeout(20)
    g.s.sendall(frame(BEGIN, {}) + frame(RUN, "CREATE (:W462In {k: %d}) RETURN 14 AS x" % k, {}, {})
                + frame(PULL, {"n": -1}))
    r = answers(g, 3)
    g.send(COMMIT)
    return g, r + answers(g, 1)
opened = [fresh(60 + k) for k in range(6)]
out["after_loss"] = [r for _, r in opened]
f.s.settimeout(20)
try:
    out["loser"] = answers(f, 1)[0].split(":")[0]
except Exception as exc:
    out["loser"] = type(exc).__name__
f.s.close()
time.sleep(0.2)
later = [fresh(70 + k) for k in range(6)]
out["after_loser_left"] = [r for _, r in later]
# The first six are still served after the loser's close.
for k, (g, _) in enumerate(opened):
    g.s.sendall(frame(RUN, "RETURN 15 AS x", {}, {}) + frame(PULL, {"n": -1}))
    out.setdefault("still_served", []).append(answers(g, 2))
print(json.dumps(out))
"""


def test_input_read_ahead_is_answered_in_order():
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "python3", "-", str(BOLT_PORT),
                          str(METRICS_PORT), DB],
                         input=INPUT_CLIENT, capture_output=True, text=True, timeout=180)
    assert out.returncode == 0, out.stderr
    r = json.loads(out.stdout.strip().splitlines()[-1])
    ok = "SUCCESS"

    def run_of(value):
        return [ok, f"RECORD:[{value}]", ok]

    assert r["one_segment"] == [ok] + run_of(7) + [ok]
    assert r["cut"] == run_of(8)
    assert r["large"] == run_of(40000)
    # The COMMIT's reply first, however early the statement behind it came.
    assert r["behind_commit"] == [ok] + run_of(9)
    assert r["behind_commit_s"] >= HOLD_S, r
    assert r["behind_commit_large"] == [ok] + run_of(40000)
    assert r["with_commit"] == [ok] + run_of(11)
    assert r["failed"] == ["FAILURE:Neo.ClientError.Statement.SyntaxError"]
    assert r["many_ignored"] == 300 and r["many_last"] == ok, r
    assert r["after_many"] == run_of(12)
    # One read for BEGIN, RUN and PULL and one for COMMIT; one write for
    # BEGIN's reply, one for RUN's and PULL's, one for COMMIT's.
    assert r["reads_per_50"] <= 2 * 50 + 2, r
    assert r["writes_per_50"] <= 3 * 50 + 2, r
    assert r["after_leaver"] == [[ok] + run_of(13) + [ok]] * 8, r

    assert r["killed"] == 1, r
    assert r["loser"] != ok, r
    assert r["after_loss"] == [[ok] + run_of(14) + [ok]] * 6, r
    assert r["after_loser_left"] == [[ok] + run_of(14) + [ok]] * 6, r
    assert r["still_served"] == [run_of(15)] * 6, r

    rows = _psql("SELECT string_agg(properties->>'k', ',' ORDER BY (properties->>'k')::int) "
                 "FROM plexaridb.pdb_nodes WHERE node_labels[1] = 'W462In';", DB).strip()
    assert rows == ("1,2,30,31,32,33,34,35,36,37,60,61,62,63,64,65,"
                    "70,71,72,73,74,75"), rows
    held = _psql("SELECT string_agg(properties->>'k', ',' ORDER BY (properties->>'k')::int) "
                 "FROM plexaridb.pdb_nodes WHERE node_labels[1] = 'W459Slow' "
                 "AND (properties->>'k')::int IN (20, 21);", DB).strip()
    assert held == "20,21", held
