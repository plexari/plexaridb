# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""A transaction's BEGIN goes to PostgreSQL with its first statement.

The server answers BEGIN at once and sends it to PostgreSQL in one pipeline
with the first RUN, so a driver's transaction wakes the backend twice, not
three times.  --eager-begin sends it when it arrives.  Either way a client
sees the same transaction:

- Until its first statement an open transaction holds no PostgreSQL
  transaction (no backend is idle in transaction); with --eager-begin it
  does from the BEGIN.
- A transaction that runs nothing commits and rolls back.
- The first statement is inside the transaction: ROLLBACK takes it back,
  COMMIT keeps it, also when BEGIN, RUN and PULL arrive in one write.
- A first statement that fails leaves the transaction failed and the
  connection usable after RESET, with nothing left open in PostgreSQL.
- RESET, and a client that goes away, before the first statement or while
  it runs, leave nothing open.
- A first statement that carries a timeout has its transaction open, and a
  BEGIN that carries one opens it in PostgreSQL when it arrives.

The suite builds its own database in the dev container and starts its own
servers there, speaking Bolt by hand inside the container.

Run with:  PDB_CONTAINER=<container> python -m pytest tests/test_bolt_begin.py
"""
import json
import os
import subprocess
import sys
import time

import pytest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_bolt_threads import BOLT_BIN, CONTAINER, PRELUDE, _exec, _psql

DB = "w462begin"
SERVERS = {"deferred": (7811, ""), "eager": (7812, "--eager-begin")}
MODES = sorted(SERVERS)


def _log(name):
    return f"/tmp/bolt_begin_{SERVERS[name][0]}.log"


def _pidfile(name):
    return f"/tmp/bolt_begin_{SERVERS[name][0]}.pid"


def _stop():
    for name in SERVERS:
        pidfile = _pidfile(name)
        _exec(f"[ -f {pidfile} ] && kill $(cat {pidfile}) 2>/dev/null; rm -f {pidfile}; exit 0")


def _start(name):
    port, flags = SERVERS[name]
    subprocess.run(
        ["docker", "exec", "-d", CONTAINER, "bash", "-c",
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
def begin_servers():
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


COMMON = r'''
db = sys.argv[2]

def open_txns():
    return int(psql(db, "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() "
                        "AND state LIKE 'idle in transaction%'"))

def settled(want=0):
    """The count of open PostgreSQL transactions, once it is `want` or 3 s have passed."""
    for _ in range(30):
        n = open_txns()
        if n == want:
            break
        time.sleep(0.1)
    return n

def frame(sig, *fields):
    import struct
    from bolt_raw_client import pack
    body = bytes([0xB0 | len(fields), sig]) + b"".join(pack(f) for f in fields)
    return struct.pack(">H", len(body)) + body + b"\x00\x00"

def one(c, sig, *fields):
    c.send(sig, *fields)
    return answers(c, 1)[0]

def count(c, label):
    return json.loads(run(c, "MATCH (n:%s) RETURN count(n) AS c" % label)[1].split(":", 1)[1])[0]
'''


def _client(mode, script, timeout=120):
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "python3", "-",
                          str(SERVERS[mode][0]), DB],
                         input=PRELUDE + COMMON + script, capture_output=True, text=True,
                         timeout=timeout)
    assert out.returncode == 0, out.stderr[-3000:]
    return json.loads(out.stdout.strip().splitlines()[-1])


@pytest.mark.parametrize("mode", MODES)
def test_begin_reaches_postgresql_with_the_first_statement(mode):
    out = _client(mode, r'''
c = connect()
out = {"begin": one(c, BEGIN, {})}
time.sleep(0.3)
out["after_begin"] = open_txns()
out["run"] = run(c, "CREATE (:W462Lazy {k: 1})")
out["after_run"] = settled(1)
out["commit"] = one(c, COMMIT)
out["after_commit"] = settled(0)
print(json.dumps(out))
''')
    assert out["begin"] == "SUCCESS"
    assert out["after_begin"] == (1 if mode == "eager" else 0)
    assert [r.split(":")[0] for r in out["run"]] == ["SUCCESS", "SUCCESS"]
    assert out["after_run"] == 1
    assert out["commit"] == "SUCCESS"
    assert out["after_commit"] == 0


@pytest.mark.parametrize("mode", MODES)
def test_a_transaction_that_runs_nothing_commits_and_rolls_back(mode):
    out = _client(mode, r'''
c = connect()
out = {"a": [one(c, BEGIN, {}), one(c, COMMIT)],
       "b": [one(c, BEGIN, {}), one(c, ROLLBACK)]}
out["then"] = run(c, "RETURN 7 AS x")
out["open"] = settled(0)
print(json.dumps(out))
''')
    assert out["a"] == ["SUCCESS", "SUCCESS"]
    assert out["b"] == ["SUCCESS", "SUCCESS"]
    assert out["then"][1].startswith("RECORD") and "7" in out["then"][1]
    assert out["open"] == 0


@pytest.mark.parametrize("mode", MODES)
def test_the_first_statement_is_inside_the_transaction(mode):
    out = _client(mode, r'''
label = "W462In" + sys.argv[1]
c = connect()
other = connect()
one(c, BEGIN, {})
run(c, "CREATE (:%s {k: 1})" % label)
out = {"other_sees": count(other, label), "rollback": one(c, ROLLBACK)}
out["after_rollback"] = count(other, label)
one(c, BEGIN, {})
run(c, "CREATE (:%s {k: 2})" % label)
out["commit"] = one(c, COMMIT)
out["after_commit"] = count(other, label)
# BEGIN and its statement in one write.
c.s.sendall(frame(BEGIN, {}) + frame(RUN, "CREATE (:%s {k: 3})" % label, {}, {}) + frame(PULL, {"n": -1}))
out["together"] = [r.split(":")[0] for r in answers(c, 3)] + [one(c, COMMIT)]
out["after_together"] = count(other, label)
print(json.dumps(out))
''')
    assert out["other_sees"] == 0 and out["after_rollback"] == 0
    assert out["rollback"] == "SUCCESS" and out["commit"] == "SUCCESS"
    assert out["after_commit"] == 1
    assert out["together"] == ["SUCCESS", "SUCCESS", "SUCCESS", "SUCCESS"]
    assert out["after_together"] == 2


@pytest.mark.parametrize("mode", MODES)
def test_a_first_statement_that_fails_leaves_the_connection_usable(mode):
    out = _client(mode, r'''
c = connect()
one(c, BEGIN, {})
c.send(RUN, "THIS IS NOT CYPHER", {}, {})
c.send(PULL, {"n": -1})
out = {"failed": [r.split(":")[0] for r in answers(c, 2)]}
out["commit"] = one(c, COMMIT).split(":")[0]
out["reset"] = one(c, RESET)
out["open"] = settled(0)
out["then"] = run(c, "RETURN 5 AS x")
one(c, BEGIN, {})
out["again"] = [r.split(":")[0] for r in run(c, "RETURN 1 AS x")] + [one(c, COMMIT)]
print(json.dumps(out))
''')
    assert out["failed"] == ["FAILURE", "IGNORED"]
    assert out["commit"] == "IGNORED"
    assert out["reset"] == "SUCCESS"
    assert out["open"] == 0
    assert out["then"][1].startswith("RECORD") and "5" in out["then"][1]
    assert out["again"] == ["SUCCESS", "RECORD", "SUCCESS", "SUCCESS"]


@pytest.mark.parametrize("mode", MODES)
def test_reset_and_a_departed_client_leave_nothing_open(mode):
    out = _client(mode, r'''
label = "W462Gone" + sys.argv[1]
c = connect()
out = {"reset": [one(c, BEGIN, {}), one(c, RESET)]}
out["after_reset"] = settled(0)
out["reuse"] = [one(c, BEGIN, {})] + [r.split(":")[0] for r in run(c, "RETURN 1 AS x")] + [one(c, COMMIT)]
# Gone before the first statement.
d = connect()
one(d, BEGIN, {})
d.s.close()
# Gone while the first statement runs.
e = connect()
one(e, BEGIN, {})
e.send(RUN, "UNWIND range(1, 20000) AS i CREATE (:%s {k: i})" % label, {}, {})
e.s.close()
out["after_close"] = settled(0)
f = connect()
out["left"] = count(f, label)
out["alive"] = run(f, "RETURN 3 AS x")
print(json.dumps(out))
''')
    assert out["reset"] == ["SUCCESS", "SUCCESS"]
    assert out["after_reset"] == 0
    assert out["reuse"] == ["SUCCESS", "SUCCESS", "RECORD", "SUCCESS", "SUCCESS"]
    assert out["after_close"] == 0
    assert out["left"] == 0
    assert out["alive"][1].startswith("RECORD") and "3" in out["alive"][1]


@pytest.mark.parametrize("mode", MODES)
def test_a_first_statement_with_a_timeout_has_its_transaction_open(mode):
    out = _client(mode, r'''
c = connect()
one(c, BEGIN, {})
c.send(RUN, "RETURN 1 AS x", {}, {"tx_timeout": 5000})
c.send(PULL, {"n": -1})
out = {"run": [r.split(":")[0] for r in answers(c, 2)]}
out["open"] = settled(1)
out["commit"] = one(c, COMMIT)
out["after"] = settled(0)
print(json.dumps(out))
''')
    assert out["run"] == ["SUCCESS", "RECORD", "SUCCESS"]
    assert out["open"] == 1
    assert out["commit"] == "SUCCESS"
    assert out["after"] == 0


@pytest.mark.parametrize("mode", MODES)
def test_a_begin_with_a_timeout_opens_its_transaction_at_once(mode):
    out = _client(mode, r'''
c = connect()
out = {"begin": one(c, BEGIN, {"tx_timeout": 5000})}
out["open"] = settled(1)
out["run"] = [r.split(":")[0] for r in run(c, "RETURN 1 AS x")]
out["commit"] = one(c, COMMIT)
out["after"] = settled(0)
print(json.dumps(out))
''')
    assert out["begin"] == "SUCCESS"
    assert out["open"] == 1
    assert out["run"] == ["SUCCESS", "RECORD", "SUCCESS"]
    assert out["commit"] == "SUCCESS"
    assert out["after"] == 0
