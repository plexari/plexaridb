# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""A raw Bolt client for the authentication tests: one script, no driver.

A driver never sends RUN before LOGON or after a failed login, so the tests
speak the protocol by hand: the handshake, chunked messages and the small
part of PackStream these messages use.  test_bolt_auth.py runs this file
inside the dev container (python3 - PORT SCENARIO KEY) against a server it
started there, and reads one JSON line: the summary of every reply.

A scenario is a list of steps, each a message the client sends; a reply is
named by its signature (SUCCESS, RECORD, IGNORED, FAILURE) and, for a
FAILURE, its code.  A closed connection is the reply "CLOSED".
"""
import json
import socket
import time
import struct
import sys

SUCCESS, RECORD, IGNORED, FAILURE = 0x70, 0x71, 0x7E, 0x7F
NAMES = {SUCCESS: "SUCCESS", RECORD: "RECORD", IGNORED: "IGNORED", FAILURE: "FAILURE"}


class Raw(bytes):
    """PackStream written by hand: a malformed value no driver would send."""


def pack(v):
    if isinstance(v, Raw):
        return bytes(v)
    if v is None:
        return b"\xC0"
    if v is True:
        return b"\xC3"
    if v is False:
        return b"\xC2"
    if isinstance(v, int):
        if -16 <= v <= 127:
            return struct.pack(">b", v)
        return b"\xCB" + struct.pack(">q", v)
    if isinstance(v, str):
        b = v.encode()
        if len(b) < 16:
            return bytes([0x80 | len(b)]) + b
        if len(b) <= 0xFFFF:
            return b"\xD1" + struct.pack(">H", len(b)) + b
        return b"\xD2" + struct.pack(">I", len(b)) + b
    if isinstance(v, list):
        return bytes([0x90 | len(v)]) + b"".join(pack(x) for x in v)
    if isinstance(v, dict):
        out = bytes([0xA0 | len(v)])
        for k, x in v.items():
            out += pack(k) + pack(x)
        return out
    raise TypeError(type(v))


def unpack(buf, i):
    m = buf[i]
    i += 1
    if m == 0xC0:
        return None, i
    if m in (0xC2, 0xC3):
        return m == 0xC3, i
    if m < 0x80:
        return m, i
    if m >= 0xF0:
        return m - 0x100, i
    if m == 0xC8:
        return struct.unpack(">b", buf[i:i + 1])[0], i + 1
    if m == 0xC9:
        return struct.unpack(">h", buf[i:i + 2])[0], i + 2
    if m == 0xCA:
        return struct.unpack(">i", buf[i:i + 4])[0], i + 4
    if m == 0xCB:
        return struct.unpack(">q", buf[i:i + 8])[0], i + 8
    if m == 0xC1:
        return struct.unpack(">d", buf[i:i + 8])[0], i + 8
    hi, lo = m & 0xF0, m & 0x0F
    if hi in (0x80, 0x90, 0xA0, 0xB0) or m in (0xD0, 0xD1, 0xD2, 0xD4, 0xD5, 0xD6, 0xD8, 0xD9, 0xDA):
        if hi in (0x80, 0x90, 0xA0, 0xB0):
            n, kind = lo, hi
        else:
            size = {0xD0: 1, 0xD4: 1, 0xD8: 1, 0xD1: 2, 0xD5: 2, 0xD9: 2, 0xD2: 4, 0xD6: 4, 0xDA: 4}[m]
            n = int.from_bytes(buf[i:i + size], "big")
            i += size
            kind = {0xD0: 0x80, 0xD1: 0x80, 0xD2: 0x80, 0xD4: 0x90, 0xD5: 0x90, 0xD6: 0x90,
                    0xD8: 0xA0, 0xD9: 0xA0, 0xDA: 0xA0}[m]
        if kind == 0x80:
            return buf[i:i + n].decode(errors="replace"), i + n
        if kind == 0x90:
            out = []
            for _ in range(n):
                x, i = unpack(buf, i)
                out.append(x)
            return out, i
        if kind == 0xA0:
            out = {}
            for _ in range(n):
                k, i = unpack(buf, i)
                x, i = unpack(buf, i)
                out[k] = x
            return out, i
        sig = buf[i]
        i += 1
        fields = []
        for _ in range(n):
            x, i = unpack(buf, i)
            fields.append(x)
        return {"sig": sig, "fields": fields}, i
    raise ValueError(hex(m))


class Conn:
    def __init__(self, port, version):
        self.s = socket.create_connection(("127.0.0.1", port), timeout=5)
        major, minor = version
        self.s.sendall(b"\x60\x60\xB0\x17" + bytes([0, 0, minor, major]) + b"\x00" * 12)
        self.version = tuple(self.recv(4)[2:][::-1])

    def recv(self, n):
        out = b""
        while len(out) < n:
            part = self.s.recv(n - len(out))
            if not part:
                raise ConnectionError
            out += part
        return out

    @staticmethod
    def frame(sig, *fields):
        """One message in chunks of at most 65,535 bytes, as the protocol
        carries a message larger than one chunk."""
        body = bytes([0xB0 | len(fields), sig]) + b"".join(pack(f) for f in fields)
        out = b""
        for i in range(0, len(body), 0xFFFF):
            part = body[i:i + 0xFFFF]
            out += struct.pack(">H", len(part)) + part
        return out + b"\x00\x00"

    def send(self, sig, *fields):
        self.s.sendall(self.frame(sig, *fields))

    def reply(self, values=False):
        data = b""
        while True:
            n = struct.unpack(">H", self.recv(2))[0]
            if n == 0:
                if data:
                    break
                continue
            data += self.recv(n)
        msg, _ = unpack(data, 0)
        name = NAMES.get(msg["sig"], hex(msg["sig"]))
        if msg["sig"] == FAILURE:
            meta = msg["fields"][0] if msg["fields"] else {}
            return f"FAILURE:{meta.get('code', '')}"
        if values and msg["sig"] == RECORD:
            return "RECORD:" + json.dumps(msg["fields"][0])
        return name


HELLO, LOGON, LOGOFF, RUN, PULL, RESET, BEGIN = 0x01, 0x6A, 0x6B, 0x10, 0x3F, 0x0F, 0x11


def step(c, what, key):
    if what == "hello":
        c.send(HELLO, {"user_agent": "auth-test/1"})
    elif what in ("hello_key", "hello_bad"):
        c.send(HELLO, {"user_agent": "auth-test/1", "scheme": "basic", "principal": "auth_test",
                       "credentials": key if what == "hello_key" else "wrong-" + key})
    elif what in ("logon_key", "logon_bad", "logon_jwt_secret"):
        cred = {"logon_key": key, "logon_bad": "wrong-" + key,
                "logon_jwt_secret": "jwt-secret-for-auth-test"}[what]
        c.send(LOGON, {"scheme": "basic", "principal": "auth_test", "credentials": cred})
    elif what == "run":
        c.send(RUN, "RETURN 1 AS x", {}, {})
    elif what == "run_bad":
        c.send(RUN, "RETURN (", {}, {})
    elif what == "run_pull":
        # pipelined, as drivers send them: both before reading a reply
        c.send(RUN, "RETURN 1 AS x", {}, {})
        c.send(PULL, {"n": -1})
        replies = []
        try:
            for _ in range(2):
                while True:
                    r = c.reply()
                    replies.append(r)
                    if r != "RECORD":
                        break
        except ConnectionError:
            replies.append("CLOSED")
        return replies
    elif what in ("pipe_good_big", "pipe_bad_big", "pipe_none_big"):
        # HELLO, LOGON (none for pipe_none_big), a RUN of about 100 KB and a
        # PULL in one write, as drivers pipeline a first query
        big = "x" * 100_000
        wire = c.frame(HELLO, {"user_agent": "auth-test/1"})
        if what != "pipe_none_big":
            cred = key if what == "pipe_good_big" else "wrong-" + key
            wire += c.frame(LOGON, {"scheme": "basic", "principal": "auth_test", "credentials": cred})
        wire += c.frame(RUN, "RETURN size($s) AS n", {"s": big}, {}) + c.frame(PULL, {"n": -1})
        replies = []
        try:
            c.s.sendall(wire)
            while True:
                r = c.reply(values=True)
                replies.append(r)
                if len(replies) >= (5 if what == "pipe_good_big" else 4):
                    break
        except (ConnectionError, OSError):
            replies.append("CLOSED")
        return replies
    elif what == "pull":
        c.send(PULL, {"n": -1})
    elif what == "begin":
        c.send(BEGIN, {})
    elif what == "reset":
        c.send(RESET)
    else:
        raise ValueError(what)
    replies = []
    while True:
        r = c.reply()
        replies.append(r)
        if r != "RECORD":
            return replies


def scripted(c, st):
    """One step of a scripted scenario (a JSON list of steps): hello and
    logon carry the auth map given, run the query given, pull returns the
    records' values."""
    op = st["op"]
    if op == "sleep":
        # Holds the connection, and whatever the server keeps for it, open.
        time.sleep(st["seconds"])
        return ["slept"]
    if op == "hello":
        c.send(HELLO, dict({"user_agent": "auth-test/1"}, **st.get("auth", {})))
    elif op == "logon":
        c.send(LOGON, st["auth"])
    elif op == "logoff":
        c.send(LOGOFF)
    elif op == "run":
        c.send(RUN, st["query"], Raw(bytes.fromhex(st["params_hex"])) if "params_hex" in st else {}, {})
    elif op == "pull":
        c.send(PULL, dict({"n": st.get("n", -1)}, **({"qid": st["qid"]} if "qid" in st else {})))
    elif op == "reset":
        c.send(RESET)
    elif op == "begin":
        c.send(BEGIN, {})
    else:
        raise ValueError(op)
    replies = []
    while True:
        r = c.reply(values=(op == "pull"))
        replies.append(r)
        if not r.startswith("RECORD"):
            return replies


def main():
    port, scenario, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    if scenario.startswith("{"):
        spec = json.loads(scenario)
        out = []
        try:
            c = Conn(port, tuple(spec["version"]))
            out.append(f"version {c.version[0]}.{c.version[1]}")
            for st in spec["steps"]:
                out.append(st["op"] + ": " + ",".join(scripted(c, st)))
        except (ConnectionError, OSError):
            out.append("CLOSED")
        print(json.dumps(out))
        return
    version, steps = SCENARIOS[scenario]
    out = []
    try:
        c = Conn(port, version)
        out.append(f"version {c.version[0]}.{c.version[1]}")
        for s in steps:
            out.append(s + ": " + ",".join(step(c, s, key)))
    except (ConnectionError, OSError):
        out.append("CLOSED")
    print(json.dumps(out))


SCENARIOS = {
    # Bolt 5.1+: HELLO carries no credentials, LOGON does.
    "v5_no_logon_run": ((5, 4), ["hello", "run", "pull"]),
    "v5_no_logon_begin": ((5, 4), ["hello", "begin", "run"]),
    "v5_bad_logon_reset_run": ((5, 4), ["hello", "logon_bad", "reset", "run", "pull"]),
    "v5_bad_logon_reset_good": ((5, 4), ["hello", "logon_bad", "reset", "logon_key", "run", "pull"]),
    "v5_jwt_secret_as_password": ((5, 4), ["hello", "logon_jwt_secret", "run", "pull"]),
    "v5_good": ((5, 4), ["hello", "logon_key", "run", "pull"]),
    # Bolt 5.0 and 4.x: HELLO carries the credentials.
    "v50_bad_hello_reset_run": ((5, 0), ["hello_bad", "reset", "run", "pull"]),
    "v50_good": ((5, 0), ["hello_key", "run", "pull"]),
    "v4_bad_hello_reset_run": ((4, 4), ["hello_bad", "reset", "run", "pull"]),
    "v4_bad_hello_reset_good": ((4, 4), ["hello_bad", "reset", "hello_key", "run", "pull"]),
    "v4_no_hello_run": ((4, 4), ["run", "pull"]),
    "v4_good": ((4, 4), ["hello_key", "run", "pull"]),
    # Edges: the order of the login messages, re-authentication, a query
    # error, and a pipelined request after a failed login.
    "v4_logon_before_hello": ((4, 4), ["logon_key", "run"]),
    "v5_second_hello": ((5, 4), ["hello", "hello", "run"]),
    "v5_good_then_bad_logon_run": ((5, 4), ["hello", "logon_key", "logon_bad", "run", "pull"]),
    "v5_query_error_reset_run": ((5, 4), ["hello", "logon_key", "run_bad", "reset", "run", "pull"]),
    "v5_bad_logon_pipelined": ((5, 4), ["hello", "logon_bad", "run_pull"]),
    # A first query larger than the pre-login limit, pipelined behind the
    # login: answered after a good login, the connection closed otherwise.
    "v5_pipelined_big_good": ((5, 4), ["pipe_good_big"]),
    "v5_pipelined_big_bad": ((5, 4), ["pipe_bad_big"]),
    "v5_pipelined_big_none": ((5, 4), ["pipe_none_big"]),
}

if __name__ == "__main__":
    main()
