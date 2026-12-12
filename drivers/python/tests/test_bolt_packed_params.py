# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Parameters in the packed form and as JSON text give a client the same rows.

The Bolt server sends a statement's parameters to PostgreSQL in their
PackStream form (pdb_cypher_bolt_packed) when every value is a null, boolean,
integer, string, list or map, and as JSON text otherwise; --packed-params off
sends JSON text always.  Two servers run here inside the dev container, one
each way, and every statement below goes to both: the replies must be the
same, refusals included, and the servers' plexaridb_bolt_params_total must
show each took the form it should.

The statements are sent by bolt_raw_client.py, which writes the parameters'
bytes as given, so a repeated key and each integer width reach the server as
a driver could send them.
"""
import json
import os
import re
import struct
import subprocess
import sys
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner

BOLT_BIN = pdb_env.bolt_bin()
CONTAINER = pdb_env.container()
CLIENT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bolt_raw_client.py")
PACKED = (7786, 8086)
JSON_TEXT = (7787, 8087)
CONNSTR = "host=/var/run/postgresql dbname=plexaridb user=postgres"


def _exec(cmd, timeout=60):
    return subprocess.run(["docker", "exec", CONTAINER, "bash", "-c", cmd],
                          capture_output=True, text=True, timeout=timeout)


def _start(ports, flag):
    bolt, metrics = ports
    log = f"/tmp/bolt_packed_{metrics}.log"
    _exec(f"pkill -f '[m]etrics-port {metrics}' 2>/dev/null; exit 0")
    time.sleep(0.5)
    subprocess.run(
        ["docker", "exec", "-d", CONTAINER, "bash", "-c",
         f"cd /plexaridb && {BOLT_BIN} --port {bolt} --metrics-port {metrics} --bind-address 127.0.0.1 "
         f"--pg-connstr '{CONNSTR}' --packed-params {flag} > {log} 2>&1"],
        capture_output=True, text=True, timeout=10)
    for _ in range(30):
        time.sleep(0.5)
        if "ready on bolt" in _exec(f"cat {log}").stdout:
            return
    pytest.fail("the packed-parameter test server did not start: " + _exec(f"cat {log}").stdout[-2000:])


@pytest.fixture(scope="module", autouse=True)
def servers():
    _start(PACKED, "on")
    _start(JSON_TEXT, "off")
    yield
    _exec(f"pkill -f '[m]etrics-port {PACKED[1]}' 2>/dev/null; "
          f"pkill -f '[m]etrics-port {JSON_TEXT[1]}' 2>/dev/null; exit 0")


def _s(t):
    b = t.encode()
    if len(b) < 16:
        return bytes([0x80 | len(b)]) + b
    if len(b) < 256:
        return b"\xd0" + bytes([len(b)]) + b
    return b"\xd1" + struct.pack(">H", len(b)) + b


def _i(v, width=None):
    if width is None:
        if -16 <= v <= 127:
            return struct.pack(">b", v)
        width = 1 if -128 <= v <= 127 else 2 if -2**15 <= v < 2**15 else 4 if -2**31 <= v < 2**31 else 8
    return {1: b"\xc8", 2: b"\xc9", 4: b"\xca", 8: b"\xcb"}[width] + \
        struct.pack({1: ">b", 2: ">h", 4: ">i", 8: ">q"}[width], v)


def _l(xs):
    return (bytes([0x90 | len(xs)]) if len(xs) < 16 else b"\xd5" + struct.pack(">H", len(xs))) + b"".join(xs)


def _m(kv):
    return bytes([0xa0 | len(kv)]) + b"".join(k + v for k, v in kv)


def _p(value):
    return _m([(_s("p"), value)])


# (name, Cypher, the parameters' bytes, whether the server sends them packed)
CASES = [
    ("null", "RETURN $p AS p", _p(b"\xc0"), True),
    ("booleans", "RETURN $p AS p", _p(_l([b"\xc2", b"\xc3"])), True),
    ("integer widths", "RETURN $p AS p",
     _p(_l([_i(v) for v in (0, -16, -17, 127, 128, -129, 32767, -32769, 2**31, -2**63, 2**63 - 1)])), True),
    ("a tiny value in 64 bits", "RETURN $p AS p", _p(_i(3, 8)), True),
    ("strings", "RETURN $p AS p", _p(_l([_s(""), _s("héllo ✓ 𝄞"), _s("x" * 300)])), True),
    ("nested", "RETURN $p AS p", _p(_m([(_s("a"), _l([_m([]), _l([])])), (_s("b"), _i(2))])), True),
    ("a repeated key", "RETURN $p AS p", _p(_m([(_s("k"), _i(1)), (_s("k"), _i(2))])), True),
    ("several parameters", "RETURN $b AS b, $a AS a", _m([(_s("a"), _i(1)), (_s("b"), _s("two"))]), True),
    ("an unwound batch", "UNWIND $rows AS r RETURN count(r) AS n, sum(r.id) AS s",
     _m([(_s("rows"), _l([_m([(_s("id"), _i(5000 + k)), (_s("name"), _s(f"p{k}"))]) for k in range(300)]))]),
     True),
    ("a float goes as JSON", "RETURN $p AS p", _p(b"\xc1" + struct.pack(">d", 1.5)), False),
    ("a date goes as JSON", "RETURN $p AS p", _p(b"\xb1\x44" + _i(19000)), False),
    ("a NUL goes as JSON, and is refused", "RETURN $p AS p", _p(_s("a\x00b")), False),
    ("a missing parameter is refused alike", "RETURN $q AS q", _p(_i(1)), True),
]


def _run(port, query, params):
    script = json.dumps({"version": [5, 0], "steps": [
        {"op": "hello", "auth": {"scheme": "none"}},
        {"op": "run", "query": query, "params_hex": params.hex()},
        {"op": "pull"},
    ]})
    with open(CLIENT) as f:
        out = subprocess.run(["docker", "exec", "-i", CONTAINER, "python3", "-", str(port), script, "unused"],
                             stdin=f, capture_output=True, text=True, timeout=60)
    assert out.returncode == 0, out.stderr
    return json.loads(out.stdout.strip().splitlines()[-1])


def _params_total(metrics_port):
    text = _exec(f"curl -s http://127.0.0.1:{metrics_port}/metrics").stdout
    return {form: int(n) for form, n in
            re.findall(r'plexaridb_bolt_params_total\{form="(\w+)",[^}]*\} (\d+)', text)}


@pytest.mark.parametrize("name,query,params,packed", CASES, ids=[c[0] for c in CASES])
def test_both_forms_give_the_same_reply(name, query, params, packed):
    before = _params_total(PACKED[1]), _params_total(JSON_TEXT[1])
    a = _run(PACKED[0], query, params)
    b = _run(JSON_TEXT[0], query, params)
    assert a == b
    assert a[1] == "hello: SUCCESS"
    after = _params_total(PACKED[1]), _params_total(JSON_TEXT[1])
    form = "packed" if packed else "json"
    assert after[0][form] == before[0][form] + 1, (name, before, after)
    assert after[1]["json"] == before[1]["json"] + 1 and after[1]["packed"] == 0, (name, before, after)
