# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Bolt authenticates a credential, and a session runs as the role that
credential proves, or not at all.

The suite builds its own database in the dev container (w401auth: two
tenants' nodes under the role backstop), an authenticator pool login that
holds nothing and is a member of the mapped roles WITH INHERIT FALSE, and
starts its own server there with an API key map and a JWT secret.  It speaks
Bolt by hand (bolt_raw_client.py, run inside the container), because a
driver never sends a request before LOGON or after a failed login.

- No request is honoured before the credentials are proven (Bolt 4.4, 5.0
  with credentials in HELLO, 5.4 with them in LOGON), and the JWT secret is
  no password.
- An API key proves the role its map gives it, whatever principal the
  client names; a single --api-key (or PLEXARIDB_API_KEY) proves its
  --api-key-role; a JWT proves its top-level "role" claim.  Each session
  sees its own tenant's rows and nothing else.
- A credential whose role does not exist, is privileged, is the pool login,
  or lacks the tenant prefix under the backstop is refused; so is a JWT
  without a role, with a nested, duplicated or escaped one, "none", no exp,
  an exp in the past, another audience, or a signature by another secret.
- A re-login runs as the new credential's role, and a failed one leaves no
  role; RESET keeps the role; a size-1 pool hands the next client a clean
  connection.
- A tenant's hop, two hops and walk are answered from the graph store,
  judged for the role the server switched to, with the SQL form's rows.
- A role's stored scope settings (ALTER ROLE ... SET) are in force for its
  session as they are for a login, merged by name; the session cannot
  change them and the next client inherits none; a role with a stored
  setting the server does not apply, one the pool login may not set, or
  one the role may set itself is refused.
- The server refuses to start with a privileged pool login, an inheriting
  one, one holding a graph table privilege, a key without a role, a JWT
  secret without an audience, a duplicate key, or open access beyond
  loopback without --insecure-open-access.
- With authentication on, the metrics port (each server here is started
  with one, which also names it for pkill) listens on loopback alone.

Run with:  PDB_CONTAINER=<container> python -m pytest tests/test_bolt_auth.py
"""
import base64
import hashlib
import hmac
import json
import os
import subprocess
import sys
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
BOLT_BIN = pdb_env.bolt_bin()

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..")
CONTAINER = pdb_env.container()
CLIENT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bolt_raw_client.py")
BOLT_PORT = 7792
METRICS_PORT = 8092
POOL1_BOLT, POOL1_METRICS = 7793, 8093
# The repeated close scenarios' server: their refused logins count against
# its address's allowance of failed logins, not the other tests' server's.
CLOSING_BOLT, CLOSING_METRICS = 7790, 8090
DB = "w401auth"
AUTHN = "w401_authenticator"
KEYS = {
    "tenant_w401a": "key-a-for-auth-test",
    "tenant_w401b": "key-b-for-auth-test",
    "w401_nosuchrole": "key-none-for-auth-test",
    "w401_super": "key-super-for-auth-test",
    "w401_noprefix": "key-noprefix-for-auth-test",
    AUTHN: "key-self-for-auth-test",
}
API_KEY = KEYS["tenant_w401a"]
JWT_SECRET = "jwt-secret-for-auth-test"
AUDIENCE = "plexaridb-auth-test"
REFUSED = "FAILURE:Neo.ClientError.Security.Unauthorized"
COUNT = "MATCH (n:W401N) RETURN count(n) AS c"
CONNSTR = f"host=/var/run/postgresql dbname={DB} user={AUTHN}"


def _exec(cmd, timeout=60):
    return subprocess.run(["docker", "exec", CONTAINER, "bash", "-c", cmd],
                          capture_output=True, text=True, timeout=timeout)


def _psql(sql, db="postgres"):
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "psql", "-U", "postgres", "-d", db,
                          "-v", "ON_ERROR_STOP=1", "-qAt"],
                         input=sql, capture_output=True, text=True, timeout=120)
    assert out.returncode == 0, out.stderr
    return out.stdout


def _start(bolt, metrics, args, log, env=""):
    _exec(f"pkill -f '[m]etrics-port {metrics}' 2>/dev/null; exit 0")
    time.sleep(0.5)
    subprocess.run(
        ["docker", "exec", "-d", CONTAINER, "bash", "-c",
         f"cd /plexaridb && {env} {BOLT_BIN} --port {bolt} --metrics-port {metrics} {args} "
         f"> {log} 2>&1"],
        capture_output=True, text=True, timeout=10)
    for _ in range(30):
        time.sleep(0.5)
        if "ready on bolt" in _exec(f"cat {log}").stdout:
            return
    pytest.fail("the auth-test server did not start: " + _exec(f"cat {log}").stdout[-2000:])


def _roles_sql(drop_only=False):
    names = ["tenant_w401a", "tenant_w401b", "w401_super", "w401_noprefix", AUTHN,
             "w401_inherit", "w401_privy"]
    out = "".join(f"DROP ROLE IF EXISTS {n};\n" for n in names)
    if drop_only:
        return out
    return out + f"""
CREATE ROLE {AUTHN} LOGIN NOINHERIT;
CREATE ROLE tenant_w401a;
CREATE ROLE tenant_w401b;
CREATE ROLE w401_super SUPERUSER;
CREATE ROLE w401_noprefix;
CREATE ROLE w401_inherit LOGIN INHERIT;
CREATE ROLE w401_privy LOGIN NOINHERIT;
GRANT tenant_w401a, tenant_w401b, w401_super, w401_noprefix TO {AUTHN};
GRANT tenant_w401a TO w401_inherit;
"""


@pytest.fixture(scope="module", autouse=True)
def auth_server():
    _exec(f"pkill -f '[m]etrics-port {METRICS_PORT}' 2>/dev/null; pkill -f '[m]etrics-port {POOL1_METRICS}' "
          f"2>/dev/null; exit 0")
    _psql(f"DROP DATABASE IF EXISTS {DB} WITH (FORCE);\n" + _roles_sql() +
          f"CREATE DATABASE {DB};\n")
    _psql(f"""
SET client_min_messages = warning;
CREATE EXTENSION plexaridb;
ALTER DATABASE {DB} SET search_path = plexaridb, public, pg_catalog;
""", DB)
    _psql("""
SET client_min_messages = warning;
SET search_path = plexaridb, public;
SELECT pdb_grant_tenant_access('tenant_w401a') IS NOT NULL;
SELECT pdb_grant_tenant_access('tenant_w401b') IS NOT NULL;
SELECT pdb_grant_tenant_access('w401_noprefix') IS NOT NULL;
GRANT SELECT ON pdb_nodes TO w401_privy;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9401001, 'W401N', ARRAY['W401N'], '{"tenant_id": "w401a"}'),
    (9401002, 'W401N', ARRAY['W401N'], '{"tenant_id": "w401a"}'),
    (9401003, 'W401N', ARRAY['W401N'], '{"tenant_id": "w401b"}'),
    (9401004, 'W401M', ARRAY['W401M'], '{"tenant_id": "w401a"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9401101, 9401001, 9401002, 'W401K'),
    (9401102, 9401001, 9401003, 'W401K'),
    (9401103, 9401002, 9401004, 'W401K'),
    (9401104, 9401003, 9401004, 'W401K'),
    (9401105, 9401003, 9401001, 'W401K');
SELECT pdb_enable_rls(enforce_role_backstop := true, tenant_role_prefix := 'tenant_') IS NOT NULL;
SELECT pdb_graph_store_build() IS NOT NULL;
""", DB)
    keymap = "# role key\n" + "".join(f"{r} {k}\n" for r, k in KEYS.items())
    subprocess.run(["docker", "exec", "-i", CONTAINER, "bash", "-c",
                    "cat > /tmp/w401_keys && chmod 600 /tmp/w401_keys"],
                   input=keymap, text=True, timeout=10, check=True)
    common = (f"--pg-connstr '{CONNSTR}' --api-key-map /tmp/w401_keys "
              f"--jwt-secret {JWT_SECRET} --jwt-audience {AUDIENCE}")
    _start(BOLT_PORT, METRICS_PORT, common, f"/tmp/bolt_auth_{METRICS_PORT}.log")
    _start(POOL1_BOLT, POOL1_METRICS, common + " --pool-min 1 --pool-max 1",
           f"/tmp/bolt_auth_{POOL1_METRICS}.log")
    _start(CLOSING_BOLT, CLOSING_METRICS, common, f"/tmp/bolt_auth_{CLOSING_METRICS}.log")
    yield
    _exec(f"pkill -f '[m]etrics-port {METRICS_PORT}' 2>/dev/null; pkill -f '[m]etrics-port {POOL1_METRICS}' "
          f"2>/dev/null; pkill -f '[m]etrics-port {CLOSING_METRICS}' "
          f"2>/dev/null; rm -f /tmp/w401_keys; exit 0")
    time.sleep(0.5)
    _psql(f"DROP DATABASE IF EXISTS {DB} WITH (FORCE);\n" + _roles_sql(drop_only=True))


def run(scenario, port=BOLT_PORT):
    with open(CLIENT) as f:
        out = subprocess.run(
            ["docker", "exec", "-i", CONTAINER, "python3", "-", str(port), scenario, API_KEY],
            stdin=f, capture_output=True, text=True, timeout=30)
    assert out.returncode == 0, out.stderr
    return json.loads(out.stdout.strip().splitlines()[-1])


def script(version, steps, port=BOLT_PORT):
    return run(json.dumps({"version": version, "steps": steps}), port)


def basic(key, principal="whoever"):
    return {"scheme": "basic", "principal": principal, "credentials": key}


def jwt(claims, secret=JWT_SECRET, raw_payload=None):
    def b64(d):
        return base64.urlsafe_b64encode(d).rstrip(b"=").decode()
    h = b64(json.dumps({"alg": "HS256", "typ": "JWT"}).encode())
    p = b64(raw_payload.encode() if raw_payload is not None else json.dumps(claims).encode())
    s = hmac.new(secret.encode(), (h + "." + p).encode(), hashlib.sha256).digest()
    return h + "." + p + "." + b64(s)


def claims(**extra):
    out = {"role": "tenant_w401a", "aud": AUDIENCE, "exp": int(time.time()) + 600}
    out.update(extra)
    return {k: v for k, v in out.items() if v is not None}


def bearer(token):
    return {"scheme": "bearer", "credentials": token}


def login_steps(version, auth):
    if tuple(version) >= (5, 1):
        return [{"op": "hello"}, {"op": "logon", "auth": auth}]
    return [{"op": "hello", "auth": auth}]


def count_as(version, auth, port=BOLT_PORT):
    return script(version, login_steps(version, auth) +
                  [{"op": "run", "query": COUNT}, {"op": "pull"}], port)


def count_of(steps):
    last = steps[-1]
    assert last.startswith("pull: RECORD:"), steps
    return json.loads(last[len("pull: RECORD:"):].split(",SUCCESS")[0])[0]


VERSIONS = [[4, 4], [5, 0], [5, 4]]


# ---- no request before the login ----

@pytest.mark.parametrize("scenario,version", [
    ("v5_no_logon_run", "5.4"),
    ("v5_bad_logon_reset_run", "5.4"),
    ("v50_bad_hello_reset_run", "5.0"),
    ("v4_bad_hello_reset_run", "4.4"),
    ("v4_no_hello_run", "4.4"),
])
def test_a_request_before_the_login_is_refused_and_closed(scenario, version):
    steps = run(scenario)
    assert steps[0] == f"version {version}"
    assert steps[-1] == "CLOSED"
    assert any(s.startswith("run: ") and s.endswith(REFUSED) for s in steps), steps
    assert not any(s.startswith("pull: ") for s in steps), steps


def test_a_transaction_before_the_login_is_refused():
    steps = run("v5_no_logon_begin")
    assert steps[-2].startswith("begin: ") and steps[-2].endswith(REFUSED), steps
    assert steps[-1] == "CLOSED", steps


def test_the_login_messages_come_in_order():
    assert run("v4_logon_before_hello") == ["version 4.4", "CLOSED"]
    steps = run("v5_second_hello")
    assert steps[:2] == ["version 5.4", "hello: SUCCESS"] and steps[-1] == "CLOSED", steps


def test_a_failed_re_login_leaves_the_session_unauthenticated():
    steps = run("v5_good_then_bad_logon_run")
    assert steps[2] == "logon_key: SUCCESS" and steps[3] == "logon_bad: " + REFUSED, steps
    assert steps[4] == "run: " + REFUSED and steps[-1] == "CLOSED", steps


# The replies queued ahead of a close with the client's bytes unread (a
# message the server refuses unread, a refusal that closes the connection)
# reach the client before the close: the event that ends the session can
# reach it before it sent them, and a socket closed with bytes unread
# resets, which can discard them at the client.  Either way by chance, so
# each runs many times, on a server of their own (CLOSING_BOLT): their
# refused logins would use up the other tests' allowance of failed logins.
PIPELINED_RUNS = 25


def test_a_pipelined_request_after_a_failed_login_is_refused():
    for _ in range(PIPELINED_RUNS):
        steps = run("v5_bad_logon_pipelined", CLOSING_BOLT)
        assert steps[-1] == "run_pull: " + REFUSED + ",CLOSED", steps


def test_a_large_first_query_pipelined_behind_the_login_is_answered():
    # Over the pre-login size limit, sent in the same write as the login: its
    # limit is the logged-in one, decided by the login in front of it.
    steps = run("v5_pipelined_big_good")
    assert steps[1] == "pipe_good_big: SUCCESS,SUCCESS,SUCCESS,RECORD:[100000],SUCCESS", steps


def test_a_large_message_before_any_login_is_closed():
    for _ in range(PIPELINED_RUNS):
        steps = run("v5_pipelined_big_none", CLOSING_BOLT)
        assert steps[1] == "pipe_none_big: SUCCESS,CLOSED", steps


def test_a_large_message_behind_a_failed_login_is_closed_unread():
    # Read whole, the RUN would be answered as refused; held to the
    # pre-login limit, the connection closes without an answer to it.
    for _ in range(PIPELINED_RUNS):
        steps = run("v5_pipelined_big_bad", CLOSING_BOLT)
        assert steps[1] == "pipe_bad_big: SUCCESS," + REFUSED + ",CLOSED", steps


def test_a_query_error_and_reset_keep_the_login():
    steps = run("v5_query_error_reset_run")
    assert steps[3].startswith("run_bad: FAILURE") and steps[4] == "reset: SUCCESS", steps
    assert steps[-1] == "pull: RECORD,SUCCESS", steps


def test_the_jwt_secret_is_no_password():
    steps = run("v5_jwt_secret_as_password")
    assert steps[2] == "logon_jwt_secret: " + REFUSED, steps
    assert steps[-1] == "CLOSED", steps


@pytest.mark.parametrize("scenario,version", [
    ("v5_good", "5.4"),
    ("v50_good", "5.0"),
    ("v4_good", "4.4"),
    ("v5_bad_logon_reset_good", "5.4"),
    ("v4_bad_hello_reset_good", "4.4"),
])
def test_the_right_key_is_honoured(scenario, version):
    steps = run(scenario)
    assert steps[0] == f"version {version}"
    assert steps[-2] == "run: SUCCESS", steps
    assert steps[-1] == "pull: RECORD,SUCCESS", steps


# ---- a credential proves a role ----

@pytest.mark.parametrize("version", VERSIONS)
@pytest.mark.parametrize("role,expected", [("tenant_w401a", 2), ("tenant_w401b", 1)])
def test_an_api_key_proves_its_role(version, role, expected):
    assert count_of(count_as(version, basic(KEYS[role]))) == expected


@pytest.mark.parametrize("version", VERSIONS)
def test_the_principal_names_no_role(version):
    # tenant a's key, whatever principal the client sends
    for principal in ("postgres", "tenant_w401b", "nosuchrole", "alice@EXAMPLE.COM"):
        assert count_of(count_as(version, basic(API_KEY, principal))) == 2


@pytest.mark.parametrize("version", VERSIONS)
@pytest.mark.parametrize("role,expected", [("tenant_w401a", 2), ("tenant_w401b", 1)])
def test_a_jwt_proves_its_role_claim(version, role, expected):
    assert count_of(count_as(version, bearer(jwt(claims(role=role))))) == expected


def test_a_locked_graph_refuses_a_tenant_until_row_security_is_applied_again():
    # pdb_enable_rls recorded its setup; a recorded policy missing, as after
    # a logical restore, locks the graph to every role but a superuser.  A
    # tenant's Bolt query is refused, and answered again once a superuser
    # has run pdb_rls_reapply().
    _psql("DROP POLICY pdb_node_role_backstop ON plexaridb.pdb_nodes;", DB)
    try:
        steps = count_as([5, 4], basic(KEYS["tenant_w401a"]))
        assert any(s.startswith(("run: FAILURE", "pull: FAILURE")) for s in steps), steps
    finally:
        _psql("SET client_min_messages = warning; SELECT count(*) FROM plexaridb.pdb_rls_reapply();", DB)
    assert count_of(count_as([5, 4], basic(KEYS["tenant_w401a"]))) == 2


@pytest.mark.parametrize("version", VERSIONS)
@pytest.mark.parametrize("which", ["w401_nosuchrole", "w401_super", "w401_noprefix", AUTHN])
def test_a_role_that_cannot_serve_a_session_is_refused(version, which):
    steps = count_as(version, basic(KEYS[which]))
    assert any(s.endswith(REFUSED) for s in steps), steps
    assert not any(s.startswith("pull: RECORD") for s in steps), steps


@pytest.mark.parametrize("version", VERSIONS)
@pytest.mark.parametrize("token", [
    "no role", "role none", "nested role", "duplicate role", "escaped role", "role not a string",
    "no exp", "expired", "other audience", "bad signature", "role too long", "control character",
])
def test_a_jwt_that_proves_no_role_is_refused(version, token):
    exp = int(time.time()) + 600
    tokens = {
        "no role": jwt(claims(role=None)),
        "role none": jwt(claims(role="none")),
        "nested role": jwt(claims(role=None, x={"role": "tenant_w401a"})),
        "duplicate role": jwt(None, raw_payload=json.dumps(claims())[:-1] + ', "role": "tenant_w401b"}'),
        "escaped role": jwt(None, raw_payload='{"role": "tenant_w401\\u0061", "aud": "%s", "exp": %d}'
                            % (AUDIENCE, exp)),
        "role not a string": jwt(claims(role=["tenant_w401a"])),
        "no exp": jwt(claims(exp=None)),
        "expired": jwt(claims(exp=int(time.time()) - 3600)),
        "other audience": jwt(claims(aud="someone-else")),
        "bad signature": jwt(claims(), secret="another-secret-for-auth-test"),
        "role too long": jwt(claims(role="tenant_" + "x" * 60)),
        "control character": jwt(claims(role="tenant_w401a\n")),
    }
    steps = count_as(version, bearer(tokens[token]))
    assert any(s.endswith(REFUSED) for s in steps), steps
    assert not any(s.startswith("pull: RECORD") for s in steps), steps


def test_a_re_login_runs_as_the_new_role_and_a_failed_one_as_none():
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(KEYS["tenant_w401a"])},
        {"op": "run", "query": COUNT}, {"op": "pull"},
        {"op": "logon", "auth": basic(KEYS["tenant_w401b"])},
        {"op": "run", "query": COUNT}, {"op": "pull"},
        {"op": "logon", "auth": basic(KEYS["w401_nosuchrole"])},
        {"op": "run", "query": COUNT},
    ])
    pulls = [s for s in steps if s.startswith("pull: ")]
    assert [count_of([p]) for p in pulls] == [2, 1], steps
    # the failed re-login is refused, and so is the request after it, which
    # closes the connection (the close can reach the client first)
    assert "logon: " + REFUSED in steps, steps
    assert steps[-1] in ("CLOSED", "run: " + REFUSED), steps


def test_reset_keeps_the_role():
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(KEYS["tenant_w401b"])},
        {"op": "run", "query": "RETURN ("}, {"op": "reset"},
        {"op": "run", "query": COUNT}, {"op": "pull"},
    ])
    assert count_of(steps) == 1, steps



@pytest.mark.parametrize("change", [
    [{"op": "logon", "auth": basic(KEYS["tenant_w401b"])}],
    [{"op": "logoff"}, {"op": "logon", "auth": basic(KEYS["tenant_w401b"])}],
])
def test_a_reset_and_new_login_read_nothing_the_last_one_left(change):
    # tenant a's result, one row pulled and two left; RESET, a new login, and
    # a PULL naming a's qid is refused
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(KEYS["tenant_w401a"])},
        {"op": "run", "query": "UNWIND [1, 2, 3] AS x RETURN x"}, {"op": "pull", "n": 1},
        {"op": "reset"},
    ] + change + [{"op": "pull", "n": -1, "qid": 0}])
    assert any(s.startswith("pull: RECORD:[1]") for s in steps), steps
    assert steps[-1].startswith("pull: FAILURE"), steps
    assert not any("RECORD:[2]" in s or "RECORD:[3]" in s for s in steps), steps


def test_a_login_with_a_result_pending_reads_none_of_it():
    # tenant a runs two statements; pulling the second leaves the first
    # pending.  A login as tenant b then is refused, and a PULL naming the
    # first's qid (0) reads none of its rows.
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(KEYS["tenant_w401a"])},
        {"op": "run", "query": "UNWIND [71, 72, 73] AS x RETURN x"},
        {"op": "run", "query": "RETURN 9 AS y"}, {"op": "pull", "n": -1, "qid": 1},
        {"op": "logon", "auth": basic(KEYS["tenant_w401b"])},
        {"op": "run", "query": "RETURN 8 AS z"}, {"op": "pull", "n": -1, "qid": 0},
    ])
    assert "pull: RECORD:[9],SUCCESS" in steps, steps
    assert steps[6].startswith("logon: FAILURE"), steps
    assert not any("RECORD:[7" in s for s in steps), steps


# ---- a tenant's reads are answered from the graph store ----

STORE_READS = [
    # tenant a's 9401001 points at its own 9401002 and at tenant b's 9401003
    ("MATCH (a)-[:W401K]->(b) WHERE id(a) = 9401001 RETURN collect(id(b)) AS x", [9401002]),
    ("MATCH (a)-[:W401K]->()-[:W401K]->(c) WHERE id(a) = 9401001 RETURN collect(DISTINCT id(c)) AS x",
     [9401004]),
    # the walk back to 9401001 runs through tenant b's node, so it is not taken
    ("MATCH (a)-[:W401K*1..3]->(c) WHERE id(a) = 9401001 RETURN collect(DISTINCT id(c)) AS x",
     [9401002, 9401004]),
]
TENANT_A = [{"op": "hello"}, {"op": "logon", "auth": basic(KEYS["tenant_w401a"])}]


def _read(query):
    return [{"op": "run", "query": query}, {"op": "pull"}]


def _registry_scans(db=DB):
    seq, idx = _psql("SELECT coalesce(seq_scan, 0), coalesce(idx_scan, 0) FROM pg_stat_user_tables "
                     "WHERE schemaname = 'plexaridb' AND relname = 'pdb_edge_types';", db).strip().split("|")
    return int(seq), int(idx)


@pytest.mark.parametrize("query,expected", STORE_READS)
def test_a_tenants_read_has_the_sql_forms_rows(query, expected):
    """The server reaches the tenant's role by SET ROLE on a pooled
    connection; the read is judged for that role, and gives the rows the
    SQL form gives the same role with the store's filter off."""
    steps = script([5, 4], TENANT_A + _read(query), POOL1_BOLT)
    assert sorted(count_of(steps)) == expected, steps
    in_sql = _psql("SET ROLE tenant_w401a;\nSET plexaridb.store_row_filter = off;\n"
                   f"SELECT r -> 'x' FROM pdb_cypher($q${query}$q$) r;\n", DB)
    assert sorted(json.loads(in_sql)) == expected, in_sql


def test_a_tenants_hop_is_answered_from_the_store():
    """A restricted session cannot read its own tallies, so the store's
    part is read from outside.  The SQL form of a typed read finds the
    type in the registry by its index; the store's form does not.  A
    statement the backend has not planned before scans the registry in
    full, so the session ends with one, which is how the backend's report
    is seen to have arrived (a backend reports once it has been idle a
    while, in one piece, and within ten seconds).  The figures are the
    database's, so the test first waits until no other backend has a
    report outstanding."""
    quiet, since = _registry_scans(), time.time()
    while time.time() - since < 11:
        time.sleep(1)
        if _registry_scans() != quiet:
            quiet, since = _registry_scans(), time.time()
    for query, _ in STORE_READS:
        probe = ("SET ROLE tenant_w401a;\nSET plexaridb.store_row_filter = {0};\nBEGIN;\n"
                 f"SELECT count(*) FROM pdb_cypher($q${query}$q$) r;\n"
                 "SELECT coalesce(idx_scan, 0) FROM pg_stat_xact_user_tables "
                 "WHERE relname = 'pdb_edge_types';\nCOMMIT;\n")
        assert int(_psql(probe.format("off"), DB).split()[-1]) > 0, query
        assert int(_psql(probe.format("on"), DB).split()[-1]) == 0, query
    seq0, idx0 = _registry_scans()
    unseen = STORE_READS[0][0].replace("AS x", f"AS x{int(time.time())}")
    out = script([5, 4], TENANT_A + [st for q, _ in STORE_READS for st in _read(q)] + _read(unseen),
                 POOL1_BOLT)
    assert not [s for s in out if "FAILURE" in s or "IGNORED" in s], out
    for _ in range(60):
        time.sleep(0.5)
        seq, idx = _registry_scans()
        if seq > seq0:
            break
    else:
        pytest.fail("the server's backend did not report its scans")
    assert idx == idx0, out


# Policies as deployments write them, each added beside the tenant policy
# for tenant a: a membership table read by IN and by a correlated EXISTS,
# and a tenant function the planner inlines, reading the current role.
# Each hides 9401004, so the hop keeps 9401002 and
# the two-hop finds nothing.
MEMBERSHIP_POLICIES = {
    "in": "node_id IN (SELECT node FROM w581bolt.members WHERE member = current_user)",
    "exists": ("EXISTS (SELECT 1 FROM w581bolt.members m "
               "WHERE m.node = pdb_nodes.node_id AND m.member = current_user)"),
    "function": "node_type <> w581bolt.hidden_label()",
}
MEMBERSHIP_READS = [(q, [9401002] if i != 1 else []) for i, (q, _) in enumerate(STORE_READS)]


@pytest.mark.parametrize("policy", sorted(MEMBERSHIP_POLICIES))
def test_a_membership_policy_has_the_sql_forms_rows_over_bolt(policy):
    _psql(f"""
SET client_min_messages = warning;
CREATE SCHEMA w581bolt;
GRANT USAGE ON SCHEMA w581bolt TO tenant_w401a;
CREATE TABLE w581bolt.members (node bigint, member name);
INSERT INTO w581bolt.members VALUES (9401001, 'tenant_w401a'), (9401002, 'tenant_w401a'),
                                    (9401004, 'someone_else');
GRANT SELECT ON w581bolt.members TO tenant_w401a;
CREATE FUNCTION w581bolt.hidden_label() RETURNS text LANGUAGE sql STABLE
    AS $f$ SELECT CASE WHEN current_user = 'tenant_w401a' THEN 'W401M' END $f$;
CREATE POLICY w581_bolt ON plexaridb.pdb_nodes AS RESTRICTIVE FOR SELECT TO tenant_w401a
    USING ({MEMBERSHIP_POLICIES[policy]});
""", DB)
    try:
        steps = script([5, 4], TENANT_A + [st for q, _ in MEMBERSHIP_READS for st in _read(q)],
                       POOL1_BOLT)
        pulls = [p for p in steps if p.startswith("pull: ")]
        assert len(pulls) == len(MEMBERSHIP_READS), steps
        for pull, (query, expected) in zip(pulls, MEMBERSHIP_READS):
            assert sorted(count_of([pull])) == expected, (query, steps)
            in_sql = _psql("SET ROLE tenant_w401a;\n"
                           "SET plexaridb.store_row_filter = off;\n"
                           f"SELECT r -> 'x' FROM pdb_cypher($q${query}$q$) r;\n", DB)
            assert sorted(json.loads(in_sql)) == expected, (query, in_sql)
    finally:
        _psql("""
SET client_min_messages = warning;
DROP POLICY w581_bolt ON plexaridb.pdb_nodes;
DROP SCHEMA w581bolt CASCADE;
""", DB)


def test_the_other_tenant_sees_its_own_side_of_the_same_hop():
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(KEYS["tenant_w401b"])},
        {"op": "run", "query": "MATCH (a)-[:W401K]->(b) WHERE id(a) = 9401001 RETURN count(b) AS c"},
        {"op": "pull"},
        {"op": "run", "query": "MATCH (a)-[:W401K]->(b) WHERE id(a) = 9401003 RETURN count(b) AS c"},
        {"op": "pull"},
    ], POOL1_BOLT)
    pulls = [count_of([p]) for p in steps if p.startswith("pull: ")]
    # 9401001 is tenant a's: no row to hop from; 9401003's two targets are tenant a's
    assert pulls == [0, 0], steps


def test_a_detach_delete_beside_a_hidden_relationship_is_refused_over_bolt():
    # 9401001 has two relationships with tenant b's 9401003, which tenant a
    # cannot see: the delete is refused with the documented refusal (42501),
    # not the store's foreign-key error, and nothing is deleted.
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(KEYS["tenant_w401a"])},
        {"op": "run", "query": "MATCH (n:W401N) WHERE id(n) = 9401001 DETACH DELETE n"},
        {"op": "pull"},
    ])
    # The raw client reports the code alone; the store's error (23503) maps
    # to another one.
    assert steps[3] == "run: FAILURE:Neo.ClientError.Security.Forbidden", steps
    left = _psql("SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_id = 9401001;\n"
                 "SELECT count(*) FROM plexaridb.pdb_edges WHERE 9401001 IN (from_node, to_node);", DB)
    assert left.split() == ["1", "3"], left


@pytest.mark.parametrize("query", [
    "CALL set_config('role', 'none', false) YIELD set_config RETURN set_config",
    "CALL set_config('session_authorization', 'postgres', false) YIELD set_config RETURN set_config",
])
def test_the_session_cannot_climb_back_to_the_pool_login(query):
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(KEYS["tenant_w401b"])},
        {"op": "run", "query": query}, {"op": "reset"},
        {"op": "run", "query": COUNT}, {"op": "pull"},
    ])
    assert steps[3].startswith("run: FAILURE"), steps
    assert count_of(steps) == 1, steps


def test_a_size_one_pool_hands_the_next_client_a_clean_connection():
    a = count_as([5, 4], basic(KEYS["tenant_w401a"]), POOL1_BOLT)
    time.sleep(0.5)
    b = count_as([5, 4], basic(KEYS["tenant_w401b"]), POOL1_BOLT)
    time.sleep(0.5)
    a2 = count_as([4, 4], basic(KEYS["tenant_w401a"]), POOL1_BOLT)
    assert (count_of(a), count_of(b), count_of(a2)) == (2, 1, 2)


# ---- the server refuses to start ----

def _refused_start(args):
    out = _exec(f"cd /plexaridb && timeout 10 {BOLT_BIN} --port 7794 --metrics-port 8094 "
                f"{args} 2>&1; echo EXIT=$?", timeout=30).stdout
    assert "ready on bolt" not in out, out
    return out


@pytest.mark.parametrize("args,why", [
    (f"--pg-connstr 'host=/var/run/postgresql dbname={DB} user=postgres' --api-key-map /tmp/w401_keys",
     "superuser"),
    (f"--pg-connstr 'host=/var/run/postgresql dbname={DB} user=w401_inherit' --api-key-map /tmp/w401_keys",
     "inherits"),
    (f"--pg-connstr 'host=/var/run/postgresql dbname={DB} user=w401_privy' --api-key-map /tmp/w401_keys",
     "privilege on a graph table"),
    (f"--pg-connstr '{CONNSTR}' --api-key k1", "--api-key-role"),
    (f"--pg-connstr '{CONNSTR}' --jwt-secret s1", "--jwt-audience"),
    (f"--pg-connstr '{CONNSTR}' --bind-address 0.0.0.0", "--insecure-open-access"),
    # the TLS library's suites are fixed: a cipher list is refused, not ignored
    (f"--pg-connstr '{CONNSTR}' --tls-ciphers ECDHE-RSA-AES128-GCM-SHA256", "cipher"),
])
def test_the_server_refuses_to_start(args, why):
    assert why in _refused_start(args)


def test_a_duplicate_key_refuses_to_start():
    _exec("printf 'tenant_w401a samekey\\ntenant_w401b samekey\\n' > /tmp/w401_dup && chmod 600 /tmp/w401_dup")
    out = _refused_start(f"--pg-connstr '{CONNSTR}' --api-key-map /tmp/w401_dup")
    _exec("rm -f /tmp/w401_dup")
    assert "configured twice" in out


def test_open_access_beyond_loopback_starts_when_asked():
    out = _exec(f"cd /plexaridb && (timeout 4 {BOLT_BIN} --port 7795 --metrics-port 8095 "
                f"--pg-connstr '{CONNSTR}' --bind-address 0.0.0.0 --insecure-open-access 2>&1; true)",
                timeout=30).stdout
    assert "ready on bolt" in out, out


def test_startup_warns_when_the_pool_login_cannot_register_sessions():
    grant = (f"GRANT USAGE ON SCHEMA plexaridb TO {AUTHN}; "
             "GRANT EXECUTE ON FUNCTION plexaridb._pdb_session_connect(text, text, text), "
             f"plexaridb._pdb_session_forget(text) TO {AUTHN};")
    cmd = (f"cd /plexaridb && (timeout 4 {BOLT_BIN} --port 7796 --metrics-port 8096 "
           f"--pg-connstr '{CONNSTR}' --api-key-map /tmp/w401_keys 2>&1; true)")
    out = _exec(cmd, timeout=30).stdout
    assert "ready on bolt" in out, out
    assert "GRANT EXECUTE ON FUNCTION plexaridb._pdb_session_connect" in out, out
    _psql(grant, DB)
    try:
        out = _exec(cmd, timeout=30).stdout
    finally:
        _psql(grant.replace("GRANT", "REVOKE").replace(" TO ", " FROM "), DB)
    assert "ready on bolt" in out, out
    assert "session registry" not in out, out


# ---- a single key ----

SINGLE_KEY = "single-key-for-auth-test"


@pytest.mark.parametrize("how,bolt,metrics", [
    ("option", 7797, 8097),
    ("environment", 7798, 8098),
])
def test_a_single_key_proves_its_role(how, bolt, metrics):
    """--api-key with --api-key-role, or PLEXARIDB_API_KEY: the key proves the
    role, and another key proves nothing.  A key given as an option is not left
    in the process's command line, which every local user can read."""
    log = f"/tmp/bolt_auth_{metrics}.log"
    if how == "option":
        _start(bolt, metrics, f"--pg-connstr '{CONNSTR}' --api-key {SINGLE_KEY} "
               "--api-key-role tenant_w401a", log)
        # the server's own process, not the shell that started it
        cmd = _exec(f"for p in $(pgrep -f '^{pdb_env.bolt_bin_pattern()} .*metrics-port {metrics}'); do "
                    f"tr '\\0' ' ' < /proc/$p/cmdline; echo; done").stdout
        assert f"--metrics-port {metrics}" in cmd and SINGLE_KEY not in cmd, cmd
    else:
        _start(bolt, metrics, f"--pg-connstr '{CONNSTR}' --api-key-role tenant_w401a", log,
               env=f"PLEXARIDB_API_KEY={SINGLE_KEY}")
    try:
        for version in VERSIONS:
            assert count_of(count_as(version, basic(SINGLE_KEY), bolt)) == 2
            steps = count_as(version, basic(KEYS["tenant_w401b"]), bolt)
            assert any(x.endswith(REFUSED) for x in steps), steps
    finally:
        _exec(f"pkill -f '[m]etrics-port {metrics}' 2>/dev/null; exit 0")


# ---- the metrics port ----

def _listeners(port):
    """The local addresses listening on port, from the kernel's socket tables."""
    out = _exec("cat /proc/net/tcp /proc/net/tcp6").stdout
    found = set()
    for row in out.splitlines():
        cols = row.split()
        if len(cols) < 4 or cols[3] != "0A" or ":" not in cols[1]:
            continue                                    # a header, or not LISTEN
        addr, p = cols[1].rsplit(":", 1)
        if int(p, 16) != port:
            continue
        if len(addr) == 8:
            found.add(".".join(str(int(addr[i:i + 2], 16)) for i in (6, 4, 2, 0)))
        else:
            found.add("::1" if addr == "0" * 24 + "01000000" else
                      "::" if addr == "0" * 32 else addr)
    return found


def test_the_metrics_port_listens_on_loopback_with_authentication_on():
    """The fixture's server authenticates Bolt and names no metrics address:
    its metrics socket is 127.0.0.1 alone, not the dual-stack wildcard the
    Bolt socket takes, and it answers there."""
    assert _listeners(BOLT_PORT) == {"::"}, _listeners(BOLT_PORT)
    assert _listeners(METRICS_PORT) == {"127.0.0.1"}, _listeners(METRICS_PORT)
    out = _exec(f"curl -s -o /dev/null -w '%{{http_code}}' http://127.0.0.1:{METRICS_PORT}/health").stdout
    assert out == "200", out


# ---- parameters off the wire ----

# A map {"v": ...} around a value written by hand.
def _param(value_hex):
    return "A18176" + value_hex


@pytest.mark.parametrize("value_hex,what", [
    ("B144" + "C1" + "4000000000000000", "a Date whose field is a float"),
    ("B044", "a Date with no field"),
    ("B24401" + "01", "a Date with two fields"),
    ("B144" + "CB" + "7FFFFFFFFFFFFFFF", "a Date past the calendar"),
    ("B174" + "CB" + "7FFFFFFFFFFFFFFF", "a LocalTime past midnight"),
    ("B174" + "FF", "a negative LocalTime"),
    ("B254" + "00" + "CB" + "7FFFFFFFFFFFFFFF", "a Time with an impossible offset"),
    ("B349" + "CB" + "7FFFFFFFFFFFFFFF" + "00" + "00", "a DateTime past the calendar"),
    ("B349" + "00" + "CB" + "7FFFFFFFFFFFFFFF" + "00", "a DateTime with impossible nanoseconds"),
    ("B349" + "00" + "00" + "CB" + "7FFFFFFFFFFFFFFF", "a DateTime with an impossible offset"),
    ("B245" + "00" + "00", "a Duration with two fields"),
    ("B445" + "CB" + "7FFFFFFFFFFFFFFF" + "00" + "00" + "00", "a Duration past any bound"),
    ("B358" + "CB" + "0000000000000001" + "01" + "02", "a Point of integers"),
    ("B358" + "01" + "C1" + "0000000000000000" + "C1" + "0000000000000000", "a Point with an unknown srid"),
    ("B144" + "CB" + "8000000000000000", "a Date at the lowest integer"),
    ("B349" + "CB" + "8000000000000000" + "00" + "00", "a DateTime at the lowest integer"),
    ("B445" + "CB" + "8000000000000000" + "00" + "00" + "00", "a Duration at the lowest integer"),
    ("B14E" + "00", "a Node"),
    ("B17A" + "00", "an unknown structure"),
    ("CC" + "03" + "010203", "bytes"),
])
@pytest.mark.parametrize("version", [[4, 4], [5, 0]])
def test_a_malformed_parameter_is_a_client_error(version, value_hex, what):
    """Refused, and the connection serves the next statement after a RESET."""
    out = script(version, login_steps(version, basic(API_KEY)) + [
        {"op": "run", "query": "RETURN $v AS v", "params_hex": _param(value_hex)},
        {"op": "reset"},
        {"op": "run", "query": "RETURN 7 AS x"},
        {"op": "pull"},
    ])
    assert out[-4].startswith("run: FAILURE:Neo.ClientError.Statement.TypeError"), (what, out)
    assert out[-1].startswith("pull: RECORD:[7]"), (what, out)


@pytest.mark.parametrize("version,tag,seconds", [
    ([4, 4], 0x46, 1793527200),     # local seconds
    ([5, 0], 0x49, 1793523600),     # seconds in UTC
])
def test_a_datetime_leaves_in_the_form_its_protocol_counts(version, tag, seconds):
    out = script(version, login_steps(version, basic(API_KEY)) + [
        {"op": "run", "query": "RETURN datetime('2026-11-01T10:00:00+01:00') AS v"},
        {"op": "pull"},
    ])
    value = json.loads(out[-1][len("pull: RECORD:"):].split(",SUCCESS")[0])[0]
    assert value == {"sig": tag, "fields": [seconds, 0, 3600]}, out


def test_a_map_shaped_like_a_node_keeps_the_encoders_depth_cap():
    """Nested far past the cap inside its own properties, it comes back or is cut
    short, and the server is alive to answer the next statement."""
    depth = 2000
    query = "RETURN " + "{_id: 1, _labels: ['x'], p: " * depth + "1" + "}" * depth + " AS v"
    out = script([5, 0], login_steps([5, 0], basic(API_KEY)) + [
        {"op": "run", "query": query},
        {"op": "pull"},
        {"op": "reset"},
        {"op": "run", "query": "RETURN 7 AS x"},
        {"op": "pull"},
    ])
    assert out[-1].startswith("pull: RECORD:[7]"), [o[:90] for o in out]


# ---- a role's stored scope settings ----

S_DB = "w498auth"
S_AUTHN = "w498_authenticator"
S_BOLT, S_METRICS = 7797, 8097
S_ROLES = ["w498_a", "w498_b", "w498_al", "w498_none", "w498_ro", "w498_self", "w498_nogrant",
           "w498_other", "w498_via", "w498_holder", "w498_eq"]
S_KEYS = {r: f"key-{r}-for-settings-test" for r in S_ROLES}
S_PARAMS = "plexaridb.tenant_id, plexaridb.allowed_labels, plexaridb.allowed_edge_types"
S_COUNT = "MATCH (n) WHERE id(n) >= 9498001 AND id(n) <= 9498005 RETURN count(n) AS c"
S_HOP = "MATCH (a)-[:W498K]->(b) WHERE id(a) = 9498001 RETURN collect(id(b)) AS x"


def _settings_roles_sql(drop_only=False):
    names = S_ROLES + [S_AUTHN]
    out = "".join(
        f"DO $$ BEGIN IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '{n}') THEN "
        f"REVOKE SET ON PARAMETER {S_PARAMS} FROM {n}; END IF; END $$;\n"
        f"DROP ROLE IF EXISTS {n};\n" for n in names)
    if drop_only:
        return out
    return out + f"CREATE ROLE {S_AUTHN} LOGIN NOINHERIT;\n" + "".join(
        f"CREATE ROLE {r} LOGIN;\nGRANT {r} TO {S_AUTHN};\n" for r in S_ROLES) + f"""
GRANT SET ON PARAMETER {S_PARAMS} TO {S_AUTHN};
ALTER ROLE w498_a SET plexaridb.tenant_id = 'alpha498';
ALTER ROLE w498_other SET plexaridb.tenant_id = 'beta498';
ALTER ROLE w498_al SET plexaridb.tenant_id = 'alpha498';
ALTER ROLE w498_b SET plexaridb.tenant_id = 'alpha498';
ALTER ROLE w498_self SET plexaridb.tenant_id = 'alpha498';
GRANT SET ON PARAMETER plexaridb.tenant_id TO w498_self;
-- may not set its tenant itself, but could switch to a role that may
ALTER ROLE w498_via SET plexaridb.tenant_id = 'alpha498';
ALTER ROLE w498_via NOINHERIT;
GRANT SET ON PARAMETER plexaridb.tenant_id TO w498_holder;
GRANT w498_holder TO w498_via;
-- a value holding the separator
ALTER ROLE w498_eq SET plexaridb.tenant_id = 'k=alpha498';
ALTER ROLE w498_ro SET plexaridb.tenant_id = 'alpha498';
ALTER ROLE w498_ro SET default_transaction_read_only = on;
ALTER ROLE w498_nogrant SET plexaridb.tenant_id = 'alpha498';
ALTER ROLE w498_nogrant SET plexaridb.current_user_id = 'w498';
""" + "".join(
        # the database denies by default, so a role that is to see a row
        # names its labels and types as well as its tenant
        f"ALTER ROLE {r} SET plexaridb.allowed_labels = 'W498N,W498M';\n"
        f"ALTER ROLE {r} SET plexaridb.allowed_edge_types = 'W498K';\n"
        for r in S_ROLES if r != "w498_none") + """
"""


@pytest.fixture(scope="module")
def settings_server(auth_server):
    _exec(f"pkill -f '[m]etrics-port {S_METRICS}' 2>/dev/null; exit 0")
    _psql(f"DROP DATABASE IF EXISTS {S_DB} WITH (FORCE);\n" + _settings_roles_sql() +
          f"CREATE DATABASE {S_DB};\n")
    _psql(f"""
SET client_min_messages = warning;
CREATE EXTENSION plexaridb;
ALTER DATABASE {S_DB} SET search_path = plexaridb, public, pg_catalog;
-- the database's row wins over the role's own, name by name
ALTER ROLE w498_b IN DATABASE {S_DB} SET plexaridb.tenant_id = 'beta498';
ALTER ROLE w498_al IN DATABASE {S_DB} SET plexaridb.allowed_labels = 'W498N';
""", S_DB)
    _psql("".join(f"SELECT pdb_grant_tenant_access('{r}') IS NOT NULL;\n" for r in S_ROLES) + """
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9498001, 'W498N', ARRAY['W498N'], '{"tenant_id": "alpha498"}'),
    (9498002, 'W498N', ARRAY['W498N'], '{"tenant_id": "alpha498"}'),
    (9498003, 'W498N', ARRAY['W498N'], '{"tenant_id": "beta498"}'),
    (9498004, 'W498M', ARRAY['W498M'], '{"tenant_id": "alpha498"}'),
    (9498005, 'W498N', ARRAY['W498N'], '{"tenant_id": "k=alpha498"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9498101, 9498001, 9498002, 'W498K'),
    (9498102, 9498001, 9498003, 'W498K'),
    (9498103, 9498001, 9498004, 'W498K');
SELECT pdb_enable_rls(default_deny := true, enforce_role_backstop := false) IS NOT NULL;
SELECT pdb_graph_store_build() IS NOT NULL;
""", S_DB)
    keymap = "".join(f"{r} {k}\n" for r, k in S_KEYS.items())
    subprocess.run(["docker", "exec", "-i", CONTAINER, "bash", "-c",
                    "cat > /tmp/w498_keys && chmod 600 /tmp/w498_keys"],
                   input=keymap, text=True, timeout=10, check=True)
    log = f"/tmp/bolt_auth_{S_METRICS}.log"
    _start(S_BOLT, S_METRICS,
           f"--pg-connstr 'host=/var/run/postgresql dbname={S_DB} user={S_AUTHN}' "
           f"--api-key-map /tmp/w498_keys --pool-min 1 --pool-max 1", log)
    yield log
    _exec(f"pkill -f '[m]etrics-port {S_METRICS}' 2>/dev/null; rm -f /tmp/w498_keys; exit 0")
    time.sleep(0.5)
    _psql(f"DROP DATABASE IF EXISTS {S_DB} WITH (FORCE);\n" + _settings_roles_sql(drop_only=True))


def _as(role, queries, then=()):
    return script([5, 4], [{"op": "hello"}, {"op": "logon", "auth": basic(S_KEYS[role])}] +
                  [st for q in queries for st in _read(q)] + list(then), S_BOLT)


def _login_count(role):
    """What a login of the role counts: the stored settings PostgreSQL
    itself applied."""
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "psql", "-U", role, "-d", S_DB, "-X", "-q",
                          "-A", "-t", "-v", "ON_ERROR_STOP=1"],
                         input=f"SELECT r::text FROM pdb_cypher($q${S_COUNT}$q$) r;",
                         capture_output=True, text=True, timeout=60)
    assert out.returncode == 0, out.stderr
    return int("".join(ch for ch in out.stdout.strip().splitlines()[-1] if ch.isdigit()))


@pytest.mark.parametrize("role,expected", [
    ("w498_a", 3),          # its tenant's three nodes
    ("w498_b", 1),          # the database's row over the role's own
    ("w498_al", 2),         # the tenant from one row, the labels from the other
    ("w498_none", 0),       # nothing stored: default-deny
    ("w498_eq", 1),         # the value is all that follows the first '='
])
def test_a_roles_stored_scope_is_in_force_as_for_a_login(settings_server, role, expected):
    steps = _as(role, [S_COUNT])
    assert count_of(steps) == expected, steps
    assert _login_count(role) == expected


def _pool_backend():
    return _psql(f"SELECT pid FROM pg_stat_activity WHERE datname = '{S_DB}' "
                 f"AND usename = '{S_AUTHN}';").split()


def test_stored_scopes_do_not_pass_between_clients_of_one_connection(settings_server):
    """One backend serves them all: the scope is cleared on it, not shed
    by replacing the connection."""
    backend = _pool_backend()
    assert len(backend) == 1
    seen = []
    for role in ["w498_a", "w498_other", "w498_none", "w498_al", "w498_a", "w498_none"]:
        seen.append(count_of(_as(role, [S_COUNT])))
        time.sleep(0.3)
    assert seen == [3, 1, 0, 2, 3, 0]
    assert _pool_backend() == backend


def test_a_re_login_carries_the_new_roles_scope_alone(settings_server):
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(S_KEYS["w498_al"])},
        {"op": "run", "query": S_COUNT}, {"op": "pull"},
        {"op": "logon", "auth": basic(S_KEYS["w498_other"])},
        {"op": "run", "query": S_COUNT}, {"op": "pull"},
        {"op": "logon", "auth": basic(S_KEYS["w498_none"])},
        {"op": "run", "query": S_COUNT}, {"op": "pull"},
    ], S_BOLT)
    assert [count_of([p]) for p in steps if p.startswith("pull: ")] == [2, 1, 0], steps


@pytest.mark.parametrize("query", [
    "CALL set_config('plexaridb.tenant_id', 'beta498', false) YIELD set_config RETURN set_config",
    "CALL set_config('plexaridb.tenant_id', NULL, false) YIELD set_config RETURN set_config",
    "CALL set_config('plexaridb.tenant_id', '', true) YIELD set_config RETURN set_config",
    # the pool login may clear it, and a role that may set it is in reach of none
    "CALL set_config('role', 'none', false) YIELD set_config RETURN set_config",
    "CALL set_config('role', 'w498_authenticator', false) YIELD set_config RETURN set_config",
])
def test_the_session_cannot_change_its_stored_scope(settings_server, query):
    steps = script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(S_KEYS["w498_a"])},
        {"op": "run", "query": query}, {"op": "reset"},
        {"op": "run", "query": S_COUNT}, {"op": "pull"},
    ], S_BOLT)
    assert steps[3].startswith("run: FAILURE"), steps
    assert count_of(steps) == 3, steps


def test_a_dropped_transaction_leaves_the_next_client_no_scope(settings_server):
    script([5, 4], [
        {"op": "hello"}, {"op": "logon", "auth": basic(S_KEYS["w498_a"])},
        {"op": "begin"}, {"op": "run", "query": S_COUNT}, {"op": "pull"},
    ], S_BOLT)
    time.sleep(0.5)
    assert count_of(_as("w498_none", [S_COUNT])) == 0


@pytest.mark.parametrize("role,why", [
    ("w498_ro", "a stored setting this server does not apply"),
    ("w498_nogrant", "GRANT SET ON PARAMETER plexaridb.current_user_id"),
    ("w498_self", "does not bind the role"),
    ("w498_via", "does not bind the role"),
])
def test_a_role_whose_stored_settings_cannot_hold_is_refused(settings_server, role, why):
    steps = _as(role, [S_COUNT])
    assert steps[2].startswith("logon: ") and steps[2].endswith(REFUSED), steps
    assert not any(s.startswith("pull: RECORD") for s in steps), steps
    assert why in _exec(f"cat {settings_server}").stdout
    # the refusal left nothing behind for the next client
    assert count_of(_as("w498_none", [S_COUNT])) == 0
    assert count_of(_as("w498_a", [S_COUNT])) == 3


def test_the_refusal_names_the_setting_and_never_its_value(settings_server):
    log = _exec(f"cat {settings_server}").stdout
    assert "alpha498" not in log and "beta498" not in log, log[-1500:]


def test_a_stored_scopes_hop_has_the_sql_forms_rows_from_the_store(settings_server):
    """The store's row filter judges the stored tenant as it judges a
    login's: the hop gives the SQL form's rows, and the store's form of it
    (which, unlike the SQL form, does not find the type through the
    registry's index) is the one a session scoped this way gets."""
    probe = ("SET plexaridb.tenant_id = 'alpha498';\nSET plexaridb.allowed_labels = 'W498N,W498M';\n"
             "SET plexaridb.allowed_edge_types = 'W498K';\nSET ROLE w498_a;\n"
             "SET plexaridb.store_row_filter = {0};\nBEGIN;\n"
             f"SELECT r::text FROM pdb_cypher($q${S_HOP}$q$) r;\n"
             "SELECT coalesce(idx_scan, 0) FROM pg_stat_xact_user_tables "
             "WHERE relname = 'pdb_edge_types';\nCOMMIT;\n")
    off, on = _psql(probe.format("off"), S_DB).split(), _psql(probe.format("on"), S_DB).split()
    assert int(off[-1]) > 0 and int(on[-1]) == 0, (off, on)
    assert off[:-1] == on[:-1]
    steps = _as("w498_a", [S_HOP])
    assert sorted(count_of(steps)) == [9498002, 9498004], steps


def test_a_scope_stored_for_the_whole_database_serves_no_one(settings_server):
    """A login gets the database's defaults too, the pool login among
    them: its connection then carries a scope no client's role set, and
    the server refuses every logon rather than lend it."""
    log = "/tmp/bolt_auth_8098.log"
    _psql(f"ALTER DATABASE {S_DB} SET plexaridb.tenant_id = 'alpha498';")
    try:
        _exec(f"cd /plexaridb && ({BOLT_BIN} --port 7798 --metrics-port 8098 "
              f"--pg-connstr 'host=/var/run/postgresql dbname={S_DB} user={S_AUTHN}' "
              f"--api-key-map /tmp/w498_keys --pool-min 1 --pool-max 1 > {log} 2>&1 &) ; exit 0")
        time.sleep(3)
        assert "ready on bolt" in _exec(f"cat {log}").stdout
        for role in ("w498_none", "w498_a"):
            steps = script([5, 4], [{"op": "hello"}, {"op": "logon", "auth": basic(S_KEYS[role])}]
                           + _read(S_COUNT), 7798)
            assert steps[2].startswith("logon: ") and steps[2].endswith(REFUSED), steps
            assert not any(s.startswith("pull: RECORD") for s in steps), steps
    finally:
        _exec("pkill -f '[m]etrics-port 8098' 2>/dev/null; exit 0")
        _psql(f"ALTER DATABASE {S_DB} RESET plexaridb.tenant_id;")


def _pool_idle():
    """The idle connections of the size-one pool, from the server's own
    metrics."""
    out = _exec(f"python3 -c \"import urllib.request as u; "
                f"print(u.urlopen('http://127.0.0.1:{S_METRICS}/metrics', timeout=5).read().decode())\"")
    for line in out.stdout.splitlines():
        if line.startswith("plexaridb_pool_idle"):
            return int(float(line.split()[-1]))
    raise AssertionError("no plexaridb_pool_idle in the metrics: " + out.stderr[-300:])


def _wait_for_idle(n, what):
    deadline = time.time() + 20
    while _pool_idle() != n:
        assert time.time() < deadline, what
        time.sleep(0.1)


def _beside_a_held_connection(held_seconds):
    """What a second client's login and count get from the size-one pool
    while a first client holds the pool's only connection for the seconds
    given and then closes.  The second client is started once the server
    itself reports the connection taken.  Returns the second client's
    steps, when it was started and when it was answered, and the earliest
    moment the first client can have closed."""
    import threading
    _wait_for_idle(1, "the pool's connection never came back from the test before")
    held = {}
    first = threading.Thread(target=lambda: held.update(steps=_as(
        "w498_a", [], [{"op": "sleep", "seconds": held_seconds}])))
    started = time.time()
    first.start()
    try:
        _wait_for_idle(0, "the first client never took the pool's connection")
        began = time.time()
        steps = _as("w498_b", [S_COUNT])
        return steps, began, time.time(), started + held_seconds
    finally:
        first.join()
        assert held["steps"][2] == "logon: SUCCESS", held


def test_a_login_waits_for_the_connection_another_client_holds(settings_server):
    """A login that finds the pool's only connection held by another
    client waits for it and is not refused.  This is the wait itself, with
    the connection held for seconds; the case it exists for, a client
    that has closed and whose connection the server is still resetting,
    lasts a few statements and cannot be held open from outside.  The
    second client is started while the first one must still hold the
    connection; were its own start slower than the rest of the hold it
    would find the connection free, and the test would pass without a
    wait."""
    steps, began, _, closes = _beside_a_held_connection(2.5)
    assert began < closes, "the second client was started after the first could have closed"
    assert steps[2] == "logon: SUCCESS", steps
    assert count_of(steps) == _login_count("w498_b"), steps


def test_a_login_is_refused_when_the_pool_stays_full(settings_server):
    """The wait has an end: a pool that stays full refuses the login with
    an error the client may retry, and the connection closes, while the
    first client still holds the connection."""
    steps, began, answered, closes = _beside_a_held_connection(12)
    assert "logon: FAILURE:Neo.TransientError.General.DatabaseUnavailable" in steps, steps
    assert steps[-1] == "CLOSED", steps
    assert answered < closes, "the refusal came only after the first client could have closed"
    assert answered - began > 2.5, "the login was refused without its wait"
