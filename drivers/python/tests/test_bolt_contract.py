# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""What a Bolt server owes a client, held for the cases a server got wrong.

Each test asserts the behaviour a Neo4j driver relies on, and runs against
the server pdb_env.bolt_bin() names (PLEXARIDB_BOLT_BIN; make bolt's build
by default).

- A client that opens a TLS port and says nothing stalls no other client.
- Requests a client sends behind a running statement are answered in order.
- --rate-limit refuses a client over its rate, and admits it again later.
- A flag on the command line wins over its environment variable, and a
  setting that is not a number stops the server at start, naming it.
- An on/off variable that is not a truth value, or TLS required with no
  certificate, stops the server at start; a port with a certificate serves
  no plaintext client.
- TLS to PostgreSQL keeps libpq's sslmode meanings (both servers).

The servers run inside the dev container on ports of their own (7810-7819,
metrics 8110-8119), as the other suites' do.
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
CONNSTR = "host=/var/run/postgresql dbname=plexaridb user=postgres"

# Run inside the container: the raw client's PackStream and framing, a
# connection over plain TCP or TLS, and the steps of one scenario.
PRELUDE = r'''
import json, socket, ssl, struct, sys, time
sys.path.insert(0, "/plexaridb/drivers/python/tests")
from bolt_raw_client import Conn, pack, unpack, NAMES, FAILURE, RECORD
HELLO, LOGON, RUN, PULL, COMMIT, BEGIN = 0x01, 0x6A, 0x10, 0x3F, 0x12, 0x11

def connect(port, tls=False, timeout=5):
    c = Conn.__new__(Conn)
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    if tls:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        s = ctx.wrap_socket(s)
    c.s = s
    s.sendall(b"\x60\x60\xB0\x17" + bytes([0, 0, 4, 5]) + b"\x00" * 12)
    c.version = tuple(c.recv(4)[2:][::-1])
    return c

def frame(sig, *fields):
    body = bytes([0xB0 | len(fields), sig]) + b"".join(pack(f) for f in fields)
    return struct.pack(">H", len(body)) + body + b"\x00\x00"

def login(c):
    c.send(HELLO, {"user_agent": "contract-test/1"})
    assert c.reply() == "SUCCESS"
    c.send(LOGON, {"scheme": "none"})
    assert c.reply() == "SUCCESS"

def replies(c, n):
    out = []
    while len(out) < n:
        out.append(c.reply())
    return out
'''


def _exec(cmd, timeout=60):
    return subprocess.run(["docker", "exec", CONTAINER, "bash", "-c", cmd],
                          capture_output=True, text=True, timeout=timeout)


def _inside(script, timeout=60):
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "python3", "-"],
                         input=PRELUDE + script, capture_output=True, text=True, timeout=timeout)
    assert out.returncode == 0, out.stderr[-2000:]
    return json.loads(out.stdout.strip().splitlines()[-1])


def _stop(metrics):
    _exec(f"pkill -f '[m]etrics-port {metrics} ' 2>/dev/null; exit 0")
    time.sleep(0.5)


def _start(bolt, metrics, args="", env=""):
    log = f"/tmp/bolt_contract_{metrics}.log"
    _stop(metrics)
    subprocess.run(["docker", "exec", "-d", CONTAINER, "bash", "-c",
                    f"cd /plexaridb && {env} {BOLT_BIN} --bind-address 127.0.0.1 --port {bolt} "
                    f"--metrics-port {metrics} --pg-connstr '{CONNSTR}' {args} > {log} 2>&1"],
                   capture_output=True, text=True, timeout=10)
    for _ in range(40):
        time.sleep(0.25)
        if "ready on bolt" in _exec(f"cat {log}").stdout:
            return log
    pytest.fail("the contract-test server did not start: " + _exec(f"cat {log}").stdout[-2000:])


# ---- a silent client on a TLS port stalls no one ----

@pytest.fixture(scope="module")
def tls_server():
    _exec("cd /tmp && openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=localhost -days 2 "
          "-keyout bolt_contract.key -out bolt_contract.crt >/dev/null 2>&1; "
          "chmod 600 /tmp/bolt_contract.key")
    _start(7810, 8110, "--tls-cert /tmp/bolt_contract.crt --tls-key /tmp/bolt_contract.key")
    yield 7810
    _stop(8110)


def test_a_silent_client_on_a_tls_port_delays_no_other(tls_server):
    out = _inside(f'''
silent = socket.create_connection(("127.0.0.1", {tls_server}), timeout=30)
time.sleep(0.5)
t0 = time.time()
try:
    c = connect({tls_server}, tls=True, timeout=4)
    login(c)
    c.send(RUN, "RETURN 1 AS x", {{}}, {{}})
    c.send(PULL, {{"n": -1}})
    r = replies(c, 3)
except Exception as e:
    r = ["ERROR " + type(e).__name__]
print(json.dumps({{"replies": r, "seconds": round(time.time() - t0, 2)}}))
silent.close()
''')
    assert out["replies"] == ["SUCCESS", "RECORD", "SUCCESS"], out
    assert out["seconds"] < 3, out


# ---- requests behind a running statement are answered in order ----

@pytest.fixture(scope="module")
def plain_server():
    _start(7811, 8111)
    yield 7811
    _stop(8111)


def test_two_statements_sent_in_one_write_are_both_answered_in_order(plain_server):
    out = _inside(f'''
c = connect({plain_server})
login(c)
c.s.sendall(frame(RUN, "RETURN 1 AS x", {{}}, {{}}) + frame(PULL, {{"n": -1}})
            + frame(RUN, "RETURN 2 AS y", {{}}, {{}}) + frame(PULL, {{"n": -1}}))
print(json.dumps(replies(c, 6)))
''')
    assert out == ["SUCCESS", "RECORD", "SUCCESS", "SUCCESS", "RECORD", "SUCCESS"], out


def test_a_commit_sent_behind_a_statement_commits_it(plain_server):
    out = _inside(f'''
c = connect({plain_server})
login(c)
c.send(BEGIN, {{}})
assert c.reply() == "SUCCESS"
c.s.sendall(frame(RUN, "CREATE (n:W538Pipe) RETURN id(n) AS i", {{}}, {{}}) + frame(PULL, {{"n": -1}})
            + frame(COMMIT))
first = replies(c, 4)
d = connect({plain_server})
login(d)
d.send(RUN, "MATCH (n:W538Pipe) WITH count(n) AS n RETURN n", {{}}, {{}})
d.send(PULL, {{"n": -1}})
d.reply()
seen = d.reply(values=True)
d.reply()
d.send(RUN, "MATCH (n:W538Pipe) DETACH DELETE n", {{}}, {{}})
d.send(PULL, {{"n": -1}})
replies(d, 2)
print(json.dumps({{"first": first, "seen": seen}}))
''')
    assert out["first"] == ["SUCCESS", "RECORD", "SUCCESS", "SUCCESS"], out
    assert out["seen"] == "RECORD:[1]", out


def test_a_whole_transaction_sent_at_once_is_answered_and_rolled_back(plain_server):
    # BEGIN, RUN, PULL and ROLLBACK in one write: each is answered SUCCESS,
    # the statement runs, and the ROLLBACK leaves nothing (not the RUN
    # answered IGNORED with no FAILURE before it).
    out = _inside(f'''
ROLLBACK = 0x13
c = connect({plain_server})
login(c)
c.s.sendall(frame(BEGIN, {{}}) + frame(RUN, "CREATE (n:W538Whole) RETURN 7 AS x", {{}}, {{}})
            + frame(PULL, {{"n": -1}}) + frame(ROLLBACK))
got = [c.reply(values=True) if i == 2 else c.reply() for i in range(5)]
c.send(RUN, "MATCH (n:W538Whole) WITH count(n) AS n RETURN n", {{}}, {{}})
c.send(PULL, {{"n": -1}})
c.reply()
left = c.reply(values=True)
print(json.dumps({{"got": got, "left": left}}))
''')
    assert out["got"] == ["SUCCESS", "SUCCESS", "RECORD:[7]", "SUCCESS", "SUCCESS"], out
    assert out["left"] == "RECORD:[0]", out


# ---- --rate-limit is applied ----

def test_a_client_over_its_rate_is_refused_and_then_admitted_again():
    _start(7812, 8112, "--rate-limit 2 --rate-limit-burst 2")
    try:
        out = _inside('''
c = connect(7812)
login(c)
got = []
for _ in range(8):
    c.send(RUN, "RETURN 1 AS x", {}, {})
    r = c.reply()
    got.append(r)
    if r == "SUCCESS":
        c.send(PULL, {"n": -1})
        replies(c, 2)
    else:
        c.send(0x0F)            # RESET after a FAILURE
        replies(c, 1)
time.sleep(2)
c.send(RUN, "RETURN 1 AS x", {}, {})
later = c.reply()
print(json.dumps({"burst": got, "later": later}))
''')
    finally:
        _stop(8112)
    assert any(r.startswith("FAILURE:Neo.TransientError.") for r in out["burst"]), out
    assert out["burst"][0] == "SUCCESS", out
    assert out["later"] == "SUCCESS", out


# ---- a flag wins over its environment variable; a number is checked ----

def test_a_flag_on_the_command_line_wins_over_its_environment_variable():
    _start(7813, 8113, "--client-idle-timeout 30", env="BOLT_CLIENT_IDLE_TIMEOUT=1")
    try:
        out = _inside('''
c = connect(7813)
login(c)
time.sleep(3)
try:
    c.send(RUN, "RETURN 1 AS x", {}, {})
    r = c.reply()
except (ConnectionError, OSError):
    r = "CLOSED"
print(json.dumps(r))
''')
    finally:
        _stop(8113)
    assert out == "SUCCESS", out


@pytest.mark.parametrize("flag,env", [
    ("--max-connections abc", ""),
    ("--client-idle-timeout 5m", ""),
    ("", "BOLT_CURSOR_TTL=soon"),
])
def test_a_setting_that_is_not_a_number_stops_the_server_naming_it(flag, env):
    out = _exec(f"cd /plexaridb && {env} timeout 5 {BOLT_BIN} --bind-address 127.0.0.1 --port 7814 "
                f"--pg-connstr '{CONNSTR}' {flag} 2>&1; echo \"exit=$?\"", timeout=20).stdout
    name = (flag.split()[0].lstrip("-") if flag else "BOLT_CURSOR_TTL")
    assert out.strip().splitlines()[-1] == "exit=1", out
    assert name in out, out


# ---- a protection asked for is given, or the server does not start ----

@pytest.mark.parametrize("env,blames", [
    ("BOLT_REQUIRE_TLS=enabled", "BOLT_REQUIRE_TLS"),
    ("BOLT_SLOW_LOG_NO_QUERY=y", "BOLT_SLOW_LOG_NO_QUERY"),
    # A value that is not text at all.
    ("BOLT_REQUIRE_TLS=$'\\xff'", "BOLT_REQUIRE_TLS"),
    ("PGSSLMODE=$'\\xff'", "PGSSLMODE"),
    ("PGSSLROOTCERT=$'\\xff'", "PGSSLROOTCERT"),
    # Understood as "on", with no certificate to serve TLS with.
    ("BOLT_REQUIRE_TLS=on", "--require-tls needs"),
    ("BOLT_REQUIRE_TLS=1", "--require-tls needs"),
    # TLS settings with no certificate to act on.
    ("BOLT_TLS_CLIENT_AUTH=required", "--tls-client-auth optional or required needs"),
    ("BOLT_TLS_CA=/tmp/bolt_contract.crt", "--tls-ca needs"),
    ("BOLT_TLS_MIN_VERSION=1.3", "--tls-min-version 1.3 needs"),
    ("BOLT_TLS_MIN_VERSION=1.3 PLEXARIDB_METRICS_TLS_CERT=/tmp/bolt_contract.crt", "--tls-min-version 1.3 needs"),
    # A certificate authority nothing would read.
    ("BOLT_TLS_CERT=/tmp/bolt_contract.crt BOLT_TLS_KEY=/tmp/bolt_contract.key "
     "BOLT_TLS_CA=/tmp/bolt_contract.crt", "--tls-ca needs --tls-client-auth"),
    ("PLEXARIDB_METRICS_TLS_CA=/tmp/bolt_contract.crt", "--metrics-tls-ca needs"),
])
def test_a_protection_the_server_cannot_give_stops_it_at_the_start(tls_server, env, blames):
    """A setting that asks for a protection is honoured or stops the
    server: an on/off variable that is not a truth value is not read as
    off, a variable that is not text is not read as unset, and a TLS
    setting with no certificate to act on, or a certificate authority no
    port would read, does not leave a server up without it.  (The TLS
    fixture is asked for its certificate files only.)"""
    out = _exec(f"cd /plexaridb && {env} timeout 5 {BOLT_BIN} --bind-address 127.0.0.1 --port 7814 "
                f"--pg-connstr '{CONNSTR}' 2>&1; echo \"exit=$?\"", timeout=20).stdout
    assert out.strip().splitlines()[-1] == "exit=1", out
    assert blames in out, out
    assert "ready on bolt" not in out, out


def test_a_plaintext_client_on_a_tls_port_is_not_served(tls_server):
    """A port that has a certificate speaks TLS only: a client that sends
    the Bolt handshake in the clear gets no version back."""
    out = _inside(f'''
s = socket.create_connection(("127.0.0.1", {tls_server}), timeout=5)
s.sendall(b"\\x60\\x60\\xB0\\x17" + bytes([0, 0, 4, 5]) + b"\\x00" * 12)
try:
    got = s.recv(4)
except OSError as e:
    got = b""
s.close()
# A TLS alert is not a Bolt version: the version reply is four bytes that
# end in the minor and major numbers the client offered.
print(json.dumps({{"bolt_version": got[2:] == bytes([4, 5]), "bytes": len(got)}}))
''')
    assert out["bolt_version"] is False, out

def test_the_minimum_tls_version_holds_on_a_metrics_port_with_its_own_certificate(tls_server):
    """--tls-min-version 1.3 is the floor of every TLS port: a metrics port
    given a certificate of its own refuses a TLS 1.2 client as the Bolt
    port does, and serves a TLS 1.3 one."""
    crt, key = "/tmp/bolt_contract.crt", "/tmp/bolt_contract.key"
    _start(7815, 8115, f"--tls-cert {crt} --tls-key {key} --tls-min-version 1.3 "
                       f"--metrics-tls-cert {crt} --metrics-tls-key {key}")
    try:
        out = _inside('''
def hello(port, top):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.maximum_version = top
    try:
        s = ctx.wrap_socket(socket.create_connection(("127.0.0.1", port), timeout=5))
        v = s.version()
        s.close()
        return v
    except (ssl.SSLError, OSError) as e:
        return "refused"
print(json.dumps({"bolt12": hello(7815, ssl.TLSVersion.TLSv1_2), "metrics12": hello(8115, ssl.TLSVersion.TLSv1_2),
                  "bolt13": hello(7815, ssl.TLSVersion.TLSv1_3), "metrics13": hello(8115, ssl.TLSVersion.TLSv1_3)}))
''')
    finally:
        _stop(8115)
    assert out == {"bolt12": "refused", "metrics12": "refused", "bolt13": "TLSv1.3", "metrics13": "TLSv1.3"}, out

    # A certificate on the metrics port alone gives the floor something to
    # act on: the server starts, Bolt in plaintext, and the floor holds.
    _start(7815, 8115, f"--tls-min-version 1.3 --metrics-tls-cert {crt} --metrics-tls-key {key}")
    try:
        out = _inside('''
def hello(top):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.maximum_version = top
    try:
        s = ctx.wrap_socket(socket.create_connection(("127.0.0.1", 8115), timeout=5))
        v = s.version()
        s.close()
        return v
    except (ssl.SSLError, OSError) as e:
        return "refused"
print(json.dumps({"metrics12": hello(ssl.TLSVersion.TLSv1_2), "metrics13": hello(ssl.TLSVersion.TLSv1_3)}))
''')
    finally:
        _stop(8115)
    assert out == {"metrics12": "refused", "metrics13": "TLSv1.3"}, out


# ---- TLS to PostgreSQL keeps libpq's sslmode meanings ----
#
# The suite's own cluster in the container serves TLS only (hostssl), with a
# certificate a test CA signed for the name localhost; a second CA signed
# nothing here.  Both servers start against it, or refuse to, as libpq's
# sslmode says.

PGTLS = "/tmp/pdb_contract_pgtls"
PGTLS_PORT = 5491


@pytest.fixture(scope="module")
def tls_cluster():
    bin_dir = _exec("ls -d /usr/lib/postgresql/*/bin | tail -1").stdout.strip()
    setup = f"""
set -e
pkill -f '[p]ostgres -D {PGTLS}/data' 2>/dev/null || true
rm -rf {PGTLS}; mkdir -p {PGTLS}; cd {PGTLS}
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=contract-ca -days 2 -keyout ca.key -out ca.crt 2>/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=other-ca -days 2 -keyout other.key -out other.crt 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=localhost -keyout server.key -out server.csr 2>/dev/null
printf 'subjectAltName=DNS:localhost\\n' > san.ext
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile san.ext -out server.crt 2>/dev/null
chown -R postgres {PGTLS}; chmod 600 server.key
su postgres -c '{bin_dir}/initdb -D {PGTLS}/data -U postgres --auth=trust' >/dev/null
cat >> data/postgresql.conf <<CONF
port = {PGTLS_PORT}
listen_addresses = '127.0.0.1'
unix_socket_directories = '{PGTLS}'
ssl = on
ssl_cert_file = '{PGTLS}/server.crt'
ssl_key_file = '{PGTLS}/server.key'
shared_preload_libraries = 'plexaridb'
CONF
printf 'local all all trust\\nhostssl all all 127.0.0.1/32 trust\\n' > data/pg_hba.conf
su postgres -c '{bin_dir}/pg_ctl -D {PGTLS}/data -l {PGTLS}/pg.log -w start' >/dev/null
su postgres -c "psql -h {PGTLS} -p {PGTLS_PORT} -X -q -c 'CREATE DATABASE pgtls' -d postgres"
su postgres -c "psql -h {PGTLS} -p {PGTLS_PORT} -X -q -c 'CREATE EXTENSION plexaridb' -d pgtls"
su postgres -c "psql -h {PGTLS} -p {PGTLS_PORT} -X -q -c 'ALTER DATABASE pgtls SET search_path = plexaridb, public' -d pgtls"
"""
    out = _exec(setup, timeout=180)
    assert out.returncode == 0, out.stdout[-1500:] + out.stderr[-1500:]
    yield
    _exec(f"su postgres -c '{bin_dir}/pg_ctl -D {PGTLS}/data -m fast stop' >/dev/null 2>&1; rm -rf {PGTLS}",
          timeout=60)


def _start_against(connstr, bolt=7812, metrics=8112):
    """Starts a server whose PostgreSQL is `connstr`; its log, and whether it
    came up."""
    log = f"/tmp/bolt_contract_{metrics}.log"
    _stop(metrics)
    subprocess.run(["docker", "exec", "-d", CONTAINER, "bash", "-c",
                    f"cd /plexaridb && {BOLT_BIN} --bind-address 127.0.0.1 --port {bolt} "
                    f"--metrics-port {metrics} --pg-connstr \"{connstr}\" > {log} 2>&1"],
                   capture_output=True, text=True, timeout=10)
    for _ in range(60):
        time.sleep(0.25)
        text = _exec(f"cat {log}").stdout
        if "ready on bolt" in text:
            return text, True
        if not _exec(f"pgrep -f '[m]etrics-port {metrics} '").stdout.strip():
            return text, False
    return _exec(f"cat {log}").stdout, False


def _ssl_backends():
    return _exec(f"su postgres -c \"psql -h {PGTLS} -p {PGTLS_PORT} -X -At -d pgtls -c "
                 f"\\\"SELECT count(*) FILTER (WHERE s.ssl), count(*) FROM pg_stat_ssl s "
                 f"JOIN pg_stat_activity a USING (pid) WHERE a.client_addr IS NOT NULL\\\"\"").stdout.strip()


@pytest.mark.parametrize("connstr", [
    f"host=localhost hostaddr=127.0.0.1 port={PGTLS_PORT} dbname=pgtls user=postgres "
    f"sslmode=verify-full sslrootcert={PGTLS}/ca.crt",
    # verify-ca checks the chain, not the name the client dialled
    f"host=127.0.0.1 port={PGTLS_PORT} dbname=pgtls user=postgres "
    f"sslmode=verify-ca sslrootcert={PGTLS}/ca.crt",
])
def test_a_checked_tls_connection_to_postgres_serves(tls_cluster, connstr):
    text, up = _start_against(connstr)
    assert up, text[-1500:]
    try:
        out = _inside('''
c = connect(7812)
login(c)
c.send(RUN, "RETURN 41 + 1 AS x", {}, {})
c.send(PULL, {"n": -1})
print(json.dumps({"r": [c.reply(values=True) if i == 1 else c.reply() for i in range(3)]}))
''')
        assert out["r"][1] == "RECORD:[42]", out
        tls, total = _ssl_backends().split("|")
        assert int(total) > 0 and tls == total, (tls, total)
    finally:
        _stop(8112)


@pytest.mark.parametrize("connstr,why", [
    (f"host=127.0.0.1 port={PGTLS_PORT} dbname=pgtls user=postgres "
     f"sslmode=verify-full sslrootcert={PGTLS}/ca.crt", "the certificate names localhost, not 127.0.0.1"),
    (f"host=localhost hostaddr=127.0.0.1 port={PGTLS_PORT} dbname=pgtls user=postgres "
     f"sslmode=verify-full sslrootcert={PGTLS}/other.crt", "another CA signed it"),
    ("host=127.0.0.1 port=5432 dbname=plexaridb user=postgres sslmode=require",
     "the dev server offers no TLS"),
])
def test_an_unchecked_postgres_server_is_refused_at_the_start(tls_cluster, connstr, why):
    text, up = _start_against(connstr)
    _stop(8112)
    assert not up, (why, text[-1500:])
