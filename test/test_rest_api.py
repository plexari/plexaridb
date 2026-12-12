#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
The Bolt server's one HTTP listener: GET /health and GET /metrics.

The server answers Bolt; its metrics port (--metrics-port) serves a health
document and the Prometheus text format, and nothing else: every other path
answers 404, the options of a REST API the server does not have are
refused, no CORS header is sent, a request is capped, and /metrics prints no graph data (label values
are fixed strings or the escaped database name).  Requests run with curl
inside the dev container; the suite FAILS when the server does not answer
there, since a skipped health suite proves nothing.

Usage:
    pytest test/test_rest_api.py -v
    PDB_CONTAINER=<container> pytest test/test_rest_api.py -v

Ports (inside the container):
    8080 - the metrics port of the server the container starts
    7687 - its Bolt port
    8181-8185 / 7781-7785 - dedicated servers this suite starts and stops
"""

import json
import os
import re
import subprocess
import sys
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner

CONTAINER = pdb_env.container()
BOLT_BIN = pdb_env.bolt_bin()
DEFAULT_PORT = 8080
CONTAINER_BOLT = 7687  # the Bolt port inside the container, where the raw client runs
CURL_TIMEOUT = 5

# Repo root, derived from this file's location (test/ is one level down) so the
# source-code audit tests below run from any checkout, not a hardcoded path.
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RAW_CLIENT = os.path.join(REPO_ROOT, "drivers", "python", "tests", "bolt_raw_client.py")


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def docker_exec(cmd, timeout=15):
    """Run a command inside the Docker container, return stdout."""
    result = subprocess.run(
        ["docker", "exec", CONTAINER, "bash", "-c", cmd],
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    return result.stdout.strip()


def docker_curl(path, port=DEFAULT_PORT, method="GET", headers=None, include_headers=False):
    """Run curl inside the container, return the response (headers first if asked)."""
    cmd = ["docker", "exec", CONTAINER, "curl", "-s", "--max-time", str(CURL_TIMEOUT)]
    if include_headers:
        cmd.extend(["-D", "-"])
    if method != "GET":
        cmd.extend(["-X", method])
    for k, v in (headers or {}).items():
        cmd.extend(["-H", f"{k}: {v}"])
    cmd.append(f"http://localhost:{port}{path}")
    return subprocess.run(cmd, capture_output=True, text=True, timeout=15).stdout


def docker_curl_status(path, port=DEFAULT_PORT, method="GET", headers=None):
    """Run curl inside the container, return the HTTP status code as a string."""
    cmd = ["docker", "exec", CONTAINER, "curl", "-s", "--max-time", str(CURL_TIMEOUT),
           "-o", "/dev/null", "-w", "%{http_code}"]
    if method != "GET":
        cmd.extend(["-X", method])
    for k, v in (headers or {}).items():
        cmd.extend(["-H", f"{k}: {v}"])
    cmd.append(f"http://localhost:{port}{path}")
    return subprocess.run(cmd, capture_output=True, text=True, timeout=15).stdout.strip()


def raw_request(request, port=DEFAULT_PORT):
    """Send bytes as they are (no client fixing a header) and return the
    response's status line, or "" when the server closed without one."""
    script = (
        "import socket,sys\n"
        "s=socket.create_connection(('127.0.0.1',int(sys.argv[1])),5)\n"
        "data=bytes.fromhex(%r)\n"
        "try:\n"
        "    s.sendall(data)\n"
        "except OSError:\n"
        "    pass\n"
        "s.settimeout(5)\n"
        "out=b''\n"
        "try:\n"
        "    while True:\n"
        "        b=s.recv(65536)\n"
        "        if not b: break\n"
        "        out+=b\n"
        "except OSError:\n"
        "    pass\n"
        "print(out.split(b'\\r\\n')[0].decode('latin-1'))\n") % request.hex()
    out = subprocess.run(["docker", "exec", "-i", CONTAINER, "python3", "-", str(port)],
                         input=script, capture_output=True, text=True, timeout=30)
    return out.stdout.strip()


def psql(query, db="plexaridb"):
    """Run a psql query inside the container, return the result."""
    result = subprocess.run(
        ["docker", "exec", CONTAINER, "psql", "-U", "postgres", "-d", db, "-t", "-A", "-c", query],
        capture_output=True, text=True, timeout=60)
    return result.stdout.strip()


def runtime_database(db, optional=""):
    """A fresh database set up as the documented install sets one up: the
    extension, which is a default install, then the optional modules that
    `optional` names, loaded by scripts/load_runtime_modules.sh."""
    psql(f"DROP DATABASE IF EXISTS {db} WITH (FORCE)", db="postgres")
    psql(f"CREATE DATABASE {db}", db="postgres")
    psql("CREATE EXTENSION plexaridb", db=db)
    psql(f"ALTER DATABASE {db} SET search_path = plexaridb, public, pg_catalog", db=db)
    load_runtime_modules(db, optional)


def load_runtime_modules(db, optional=""):
    """Load the optional modules `optional` names into `db`, as an operator
    who turns one on would.  With none named the loader loads nothing."""
    out = subprocess.run(
        ["bash", os.path.join(REPO_ROOT, "scripts", "load_runtime_modules.sh"), CONTAINER, db],
        capture_output=True, text=True, timeout=600,
        env=dict(os.environ, PDB_OPTIONAL_MODULES=optional))
    assert out.returncode == 0, out.stdout + out.stderr


def start_server(bolt_port, metrics_port, args, connstr="host=/var/run/postgresql dbname=plexaridb"):
    """Start the tree's server (the bind-mounted build) on its own ports; the
    metrics port names it for pkill.  Returns its log."""
    stop_server(metrics_port)
    log = f"/tmp/metrics_suite_{metrics_port}.log"
    # PLEXARIDB_BOLT_THREADS=1 runs the suite's own servers on one event loop.
    threads = os.environ.get("PLEXARIDB_BOLT_THREADS")
    if threads and "--threads" not in args:
        args = f"--threads {int(threads)} {args}"
    subprocess.run(
        ["docker", "exec", "-d", CONTAINER, "bash", "-c",
         f"cd /plexaridb && {BOLT_BIN} --port {bolt_port} --metrics-port {metrics_port} "
         f"--pg-connstr \"{connstr}\" --log-level info {args} > {log} 2>&1"],
        capture_output=True, text=True, timeout=10)
    for _ in range(30):
        time.sleep(0.5)
        out = docker_exec(f"cat {log}")
        if "metrics endpoint ready" in out:
            return out
    pytest.fail(f"the server on {metrics_port} did not start: " + docker_exec(f"cat {log}")[-2000:])


def stop_server(metrics_port):
    docker_exec(f"pkill -f '[m]etrics-port {metrics_port}' 2>/dev/null; exit 0")
    time.sleep(0.5)


def listeners(port):
    """The local addresses listening on port, from the kernel's socket tables."""
    found = set()
    for row in docker_exec("cat /proc/net/tcp /proc/net/tcp6").splitlines():
        cols = row.split()
        if len(cols) < 4 or cols[3] != "0A" or ":" not in cols[1]:
            continue                                    # a header, or not LISTEN
        addr, p = cols[1].rsplit(":", 1)
        if int(p, 16) != port:
            continue
        if len(addr) == 8:
            found.add(".".join(str(int(addr[i:i + 2], 16)) for i in (6, 4, 2, 0)))
        else:
            found.add("::" if addr == "0" * 32 else addr)
    return found


def bolt(queries, port=CONTAINER_BOLT):
    """Run each query over Bolt 4.4 (the raw client, inside the container)
    against the open-access server; returns the client's step log."""
    steps = [{"op": "hello", "auth": {"scheme": "none"}}]
    for q in queries:
        steps += [{"op": "run", "query": q}, {"op": "pull"}, {"op": "reset"}]
    with open(RAW_CLIENT) as f:
        out = subprocess.run(
            ["docker", "exec", "-i", CONTAINER, "python3", "-", str(port),
             json.dumps({"version": [4, 4], "steps": steps}), "unused"],
            stdin=f, capture_output=True, text=True, timeout=60)
    assert out.returncode == 0, out.stderr
    return json.loads(out.stdout.strip().splitlines()[-1])


def metric_value(text, prefix):
    """The value of the first series whose line starts with prefix, or 0."""
    for line in text.splitlines():
        if line.startswith(prefix):
            return float(line.split()[-1])
    return 0.0


@pytest.fixture(scope="module", autouse=True)
def server_answers():
    """The container's server must answer /health: a suite that skips when
    it does not proves nothing."""
    for _ in range(10):
        if docker_curl_status("/health") == "200":
            return
        time.sleep(1)
    pytest.fail(f"the server in {CONTAINER} does not answer /health on port {DEFAULT_PORT}: "
                "start it with --metrics-port 8080 (docker-compose.yml)")


# ---------------------------------------------------------------------------
# GET /health
# ---------------------------------------------------------------------------


class TestHealthEndpoints:
    """The health document: status, uptime, version, connections, pool."""

    def test_health_returns_200(self):
        assert docker_curl_status("/health") == "200"

    def test_health_is_the_documented_json(self):
        doc = json.loads(docker_curl("/health"))
        assert doc["status"] == "ok", doc
        assert isinstance(doc["uptime_seconds"], int), doc
        assert "version" in doc, doc
        assert set(doc["connections"]) == {"bolt", "http"}, doc
        assert set(doc["pool"]) == {"total", "idle", "max", "checkouts"}, doc

    def test_health_takes_a_query_string(self):
        assert docker_curl_status("/health?probe=1") == "200"

    def test_health_post_returns_405(self):
        assert docker_curl_status("/health", method="POST") == "405"

    def test_health_options_returns_405(self):
        assert docker_curl_status("/health", method="OPTIONS") == "405"


# ---------------------------------------------------------------------------
# GET /metrics
# ---------------------------------------------------------------------------


class TestMetricsEndpoints:
    """The Prometheus text format: process, connection, pool and error figures."""

    def setup_method(self):
        self.metrics = docker_curl("/metrics")

    def test_metrics_returns_200(self):
        assert docker_curl_status("/metrics") == "200"

    @pytest.mark.parametrize("name", [
        "plexaridb_up 1", "plexaridb_uptime_seconds", "plexaridb_connections_active",
        "plexaridb_pool_total", "plexaridb_pool_idle", "plexaridb_pool_max",
        "plexaridb_pool_checkouts_total", "plexaridb_requests_total", "plexaridb_errors_total",
        "plexaridb_bolt_socket_reads_total{", "plexaridb_bolt_socket_writes_total{",
        'plexaridb_bolt_params_total{form="packed"', 'plexaridb_bolt_params_total{form="json"',
        "plexaridb_build_info", "process_start_time_seconds", "process_resident_memory_bytes",
        "process_open_fds",
    ])
    def test_metrics_has(self, name):
        assert name in self.metrics

    def test_metrics_takes_a_query_string(self):
        assert docker_curl_status("/metrics?scrape=1") == "200"

    def test_metrics_post_returns_405(self):
        assert docker_curl_status("/metrics", method="POST") == "405"

    def test_help_type_count_match(self):
        lines = self.metrics.splitlines()
        assert sum(x.startswith("# HELP") for x in lines) == sum(x.startswith("# TYPE") for x in lines)

    def test_prometheus_content_type(self):
        head = docker_curl("/metrics", include_headers=True)
        assert "Content-Type: text/plain; version=0.0.4" in head

    def test_prometheus_no_eof(self):
        assert self.metrics.count("# EOF") == 0

    def test_openmetrics_content_type_and_eof(self):
        head = docker_curl("/metrics", headers={"Accept": "application/openmetrics-text"},
                           include_headers=True)
        assert "Content-Type: application/openmetrics-text" in head
        assert head.rstrip().endswith("# EOF")

    def test_mixed_accept_prefers_openmetrics(self):
        head = docker_curl("/metrics", include_headers=True, headers={
            "Accept": "text/plain;version=0.0.4,application/openmetrics-text;version=1.0.0"})
        assert "Content-Type: application/openmetrics-text" in head


class TestPerOperationMetrics:
    """Per-operation counters and latency histograms; a Bolt query moves the
    bolt operation's success counter."""

    def setup_method(self):
        self.metrics = docker_curl("/metrics")

    @pytest.mark.parametrize("text", [
        "# TYPE plexaridb_op_success_total counter", "# TYPE plexaridb_op_errors_total counter",
        "# TYPE plexaridb_op_duration_ms histogram", 'op="cypher"', 'op="algorithm"', 'op="bolt"',
        'le="1"', 'le="100"', 'le="+Inf"', "plexaridb_op_duration_ms_sum",
        "plexaridb_op_duration_ms_count",
    ])
    def test_series_present(self, text):
        assert text in self.metrics

    def test_bolt_queries_move_the_bolt_counters(self):
        ok = 'plexaridb_op_success_total{op="bolt"'
        before = docker_curl("/metrics")
        steps = bolt(["RETURN 42 AS val", "UNWIND [1, 0] AS x RETURN 1 / x"])
        assert any(s.startswith("pull: RECORD") for s in steps), steps
        after = docker_curl("/metrics")
        assert metric_value(after, ok) - metric_value(before, ok) >= 1, steps
        assert any("FAILURE" in s for s in steps), steps


class TestPlanCacheMetrics:
    """The plan cache's figures (pdb_cypher_cache_stats on a pool connection)."""

    def setup_method(self):
        self.metrics = docker_curl("/metrics")

    @pytest.mark.parametrize("text", [
        "HELP plexaridb_plan_cache_hits_total", "HELP plexaridb_plan_cache_misses_total",
        "HELP plexaridb_plan_cache_hit_ratio", "HELP plexaridb_plan_cache_entries",
        "HELP plexaridb_plan_cache_memory_bytes", "TYPE plexaridb_plan_cache_hits_total counter",
        "TYPE plexaridb_plan_cache_entries gauge", "plan_cache_hits_total{database=",
    ])
    def test_plan_cache_series(self, text):
        assert text in self.metrics


# ---------------------------------------------------------------------------
# /metrics prints no graph data, and every label value is fixed or escaped
# ---------------------------------------------------------------------------

SERIES = re.compile(
    r'^([a-zA-Z_:][a-zA-Z0-9_:]*)'
    r'(\{(?:[a-zA-Z_][a-zA-Z0-9_]*="(?:\\.|[^"\\\n])*",?)*\})? '
    r'(-?[0-9.]+(?:e[+-]?[0-9]+)?|\+Inf|-Inf|NaN)$')
LABEL = re.compile(r'([a-zA-Z_][a-zA-Z0-9_]*)="((?:\\.|[^"\\])*)"')


def parse_exposition(text):
    """Every series line as (name, {label: value}); a line outside the
    grammar fails the caller's test."""
    out = []
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        m = SERIES.match(line)
        assert m, f"not a series line: {line!r}"
        out.append((m.group(1), dict(LABEL.findall(m.group(2) or ""))))
    return out


class TestMetricsLabels:
    """A node labelled  x"} 999<newline>plexaridb_up{x="  adds no series:
    /metrics reads no label or type name (scripts/check-metrics-labels.sh
    holds the code to it).  A label name printed unescaped would forge
    both series."""

    LABEL_TEXT = 'W481x"} 999\nplexaridb_up{x="'

    @classmethod
    def setup_class(cls):
        cypher = "CREATE (:`" + cls.LABEL_TEXT + "`)"
        psql("SELECT plexaridb.pdb_cypher($q$" + cypher + "$q$)")
        assert psql("SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type LIKE 'W481x%'") == "1"
        cls.metrics = docker_curl("/metrics")

    @classmethod
    def teardown_class(cls):
        psql("DELETE FROM plexaridb.pdb_nodes WHERE node_type LIKE 'W481x%'")

    def test_every_line_is_in_the_exposition_grammar(self):
        assert parse_exposition(self.metrics)

    def test_the_label_adds_no_series(self):
        assert "W481x" not in self.metrics
        ups = [s for s in parse_exposition(self.metrics) if s[0] == "plexaridb_up"]
        assert ups == [("plexaridb_up", {})], ups

    def test_no_graph_composition_series(self):
        names = {n for n, _ in parse_exposition(self.metrics)}
        assert not names & {"plexaridb_nodes_total", "plexaridb_edges_total"}, names

    def test_label_names_are_the_fixed_set(self):
        labels = {k for _, ls in parse_exposition(self.metrics) for k in ls}
        assert labels <= {"database", "type", "op", "le", "version", "loop", "form"}, labels

    def test_label_values_are_fixed_strings_or_the_database(self):
        for name, ls in parse_exposition(self.metrics):
            assert ls.get("database", "plexaridb") == "plexaridb", (name, ls)
            assert ls.get("type", "bolt") in ("bolt", "http"), (name, ls)
            assert ls.get("op", "bolt") in ("cypher", "algorithm", "bolt"), (name, ls)


class TestDefaultGraphPartial:
    """plexaridb_default_graph_partial follows the database's departure
    marker: 1 once a row is written outside the default graph (reads then
    filter on membership and the store's single-graph tiers decline), 0
    again once pdb_default_graph_rederive() finds no such row.  A database
    of its own, so the marker set here reaches no other suite."""

    BOLT, METRICS = 7786, 8186
    DB = "w618partial"

    @classmethod
    def setup_class(cls):
        psql(f"DROP DATABASE IF EXISTS {cls.DB} WITH (FORCE)", db="postgres")
        psql(f"CREATE DATABASE {cls.DB}", db="postgres")
        psql("CREATE EXTENSION plexaridb", db=cls.DB)
        start_server(cls.BOLT, cls.METRICS, "--insecure-open-access",
                     connstr=f"host=/var/run/postgresql dbname={cls.DB} user=postgres")

    @classmethod
    def teardown_class(cls):
        stop_server(cls.METRICS)
        psql(f"DROP DATABASE IF EXISTS {cls.DB} WITH (FORCE)", db="postgres")

    def gauge(self, want):
        """The series' value once it reads want; the server reads the
        marker every ten seconds."""
        line = re.compile(r'^plexaridb_default_graph_partial\{database="%s"\} ([01])$' % self.DB, re.M)
        seen = None
        for _ in range(50):
            m = line.search(docker_curl("/metrics", port=self.METRICS))
            seen = m.group(1) if m else None
            if seen == want:
                return seen
            time.sleep(0.5)
        return seen

    def test_the_marker_moves_the_series(self):
        assert self.gauge("0") == "0"
        psql("INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)"
             " VALUES (961811, 'W618Away', ARRAY['W618Away'])", db=self.DB)
        psql("SELECT plexaridb.pdb_remove_node_from_graph(961811, 'default')", db=self.DB)
        assert self.gauge("1") == "1"
        psql("DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'W618Away'", db=self.DB)
        assert psql("SELECT plexaridb.pdb_default_graph_rederive()", db=self.DB) == "t"
        assert self.gauge("0") == "0"

    def test_help_and_type(self):
        text = docker_curl("/metrics", port=self.METRICS)
        assert "# HELP plexaridb_default_graph_partial " in text
        assert "# TYPE plexaridb_default_graph_partial gauge" in text


class TestDatabaseLabelEscaped:
    """The database label is escaped for the exposition format: a database
    named with a double quote prints as \\" inside the label."""

    BOLT, METRICS = 7783, 8183

    @classmethod
    def setup_class(cls):
        psql('DROP DATABASE IF EXISTS "w481""esc" WITH (FORCE)', db="postgres")
        psql('CREATE DATABASE "w481""esc"', db="postgres")
        psql("CREATE EXTENSION plexaridb", db='w481"esc')
        start_server(cls.BOLT, cls.METRICS, "--insecure-open-access",
                     connstr="host=/var/run/postgresql dbname='w481\\\"esc' user=postgres")

    @classmethod
    def teardown_class(cls):
        stop_server(cls.METRICS)
        psql('DROP DATABASE IF EXISTS "w481""esc" WITH (FORCE)', db="postgres")

    def test_the_quote_is_escaped(self):
        text = docker_curl("/metrics", port=self.METRICS)
        assert "plexaridb_up 1" in text, text[:500]
        assert 'database="w481\\"esc"' in text, text[:800]
        values = {ls.get("database") for _, ls in parse_exposition(text)} - {None}
        assert values == {'w481\\"esc'}, values


# ---------------------------------------------------------------------------
# No REST surface: paths, options, CORS
# ---------------------------------------------------------------------------


class TestRemovedSurface:
    """The server has no REST API, OpenAPI document, CORS or HTTP
    authentication: their paths answer 404, their options are refused."""

    @pytest.mark.parametrize("method,path", [
        ("POST", "/cypher"), ("GET", "/cypher"), ("POST", "/cypher/analyze"),
        ("POST", "/cypher/profile"), ("GET", "/cypher/cache-stats"), ("GET", "/nodes"),
        ("POST", "/nodes"), ("GET", "/nodes/1"), ("DELETE", "/nodes/1"), ("GET", "/edges"),
        ("POST", "/nodes/batch-delete"), ("POST", "/batch"), ("GET", "/neighbors?id=1"),
        ("GET", "/cdc/poll?consumer_group=x"), ("POST", "/cdc/commit"), ("GET", "/cdc/status"),
        ("GET", "/openapi.json"), ("GET", "/healthzzz"), ("GET", "/metrics/x"),
        ("GET", "/health/"), ("GET", "/"), ("OPTIONS", "/cypher"), ("GET", "/ws"),
    ])
    def test_a_removed_path_answers_404(self, method, path):
        assert docker_curl_status(path, method=method) == "404", (method, path)

    @pytest.mark.parametrize("method,path", [
        ("GET", "/health"), ("GET", "/metrics"), ("OPTIONS", "/health"), ("GET", "/cypher"),
    ])
    def test_no_cors_header(self, method, path):
        head = docker_curl(path, method=method, include_headers=True,
                           headers={"Origin": "https://example.com"})
        assert head.startswith("HTTP/1.1"), head
        assert "access-control-" not in head.lower(), head
        assert "x-content-type-options: nosniff" in head.lower(), head

    @pytest.mark.parametrize("args", [
        "--http-port 8189", "--cors-origin https://example.com", "--cors-methods GET",
        "--cors-headers X", "--cors-max-age 5", "--cors-disabled", "--public-metrics",
        "--query-timeout 5", "--max-request-size 4", "--graphql-port 8189",
        "--subscription-poll-ms 100", "-g 8189",
    ])
    def test_a_removed_option_is_refused(self, args):
        out = docker_exec(
            f"cd /plexaridb && timeout 5 {BOLT_BIN} --port 7789 {args} "
            f"--pg-connstr 'host=/var/run/postgresql dbname=plexaridb' 2>&1; echo rc=$?")
        assert out.splitlines()[-1] == "rc=1", (args, out[-500:])
        assert "unrecognized option" in out or "invalid option" in out, (args, out[-500:])
        assert "ready on" not in out, (args, out[-500:])

    def test_help_names_no_removed_option(self):
        help_text = docker_exec(f"cd /plexaridb && {BOLT_BIN} --help 2>&1 || true")
        assert "--metrics-port" in help_text and "--metrics-bind-address" in help_text
        for gone in ("--http-port", "--cors", "--public-metrics", "PUBLIC_METRICS", "CORS",
                     "--query-timeout", "--max-request-size", "REST"):
            assert gone not in help_text, gone


# ---------------------------------------------------------------------------
# Requests are capped and Content-Length is read strictly
# ---------------------------------------------------------------------------


class TestRequestLimits:
    """A request is a GET line and its headers, capped at 64 KB; a
    Content-Length that is negative, not a number or past the cap refuses it."""

    @pytest.mark.parametrize("value", ["-5", "abc", "99999999999999999999", "70000", "1 2"])
    def test_a_bad_content_length_is_refused(self, value):
        req = f"GET /health HTTP/1.1\r\nHost: x\r\nContent-Length: {value}\r\n\r\n".encode()
        assert raw_request(req).startswith("HTTP/1.1 400"), value

    def test_a_plain_request_is_served(self):
        req = b"GET /health HTTP/1.1\r\nHost: x\r\ncontent-length: 0\r\n\r\n"
        assert raw_request(req).startswith("HTTP/1.1 200")

    def test_headers_past_the_cap_are_refused(self):
        req = b"GET /health HTTP/1.1\r\nHost: x\r\nX-Pad: " + b"a" * (70 * 1024) + b"\r\n\r\n"
        status = raw_request(req)
        assert status.startswith("HTTP/1.1 400") or status == "", status
        assert docker_curl_status("/health") == "200"


# ---------------------------------------------------------------------------
# Where the metrics port listens
# ---------------------------------------------------------------------------


class TestMetricsBindAddress:
    """The metrics socket binds loopback unless --metrics-bind-address names
    another address; --bind-address (the Bolt socket's) does not count.
    Beyond loopback without mTLS the server warns at start.  (With Bolt
    authentication on: drivers/python/tests/test_bolt_auth.py.)"""

    def test_bind_address_does_not_move_the_metrics_socket(self):
        try:
            start_server(7781, 8181, "--bind-address 0.0.0.0 --insecure-open-access")
            assert listeners(7781) == {"0.0.0.0"}, listeners(7781)
            assert listeners(8181) == {"127.0.0.1"}, listeners(8181)
        finally:
            stop_server(8181)

    def test_beyond_loopback_without_mtls_warns(self):
        try:
            log = start_server(7782, 8182, "--metrics-bind-address 0.0.0.0 --insecure-open-access")
            assert listeners(8182) == {"0.0.0.0"}, listeners(8182)
            assert "beyond loopback without mTLS" in log, log[-2000:]
            assert docker_curl_status("/health", port=8182) == "200"
        finally:
            stop_server(8182)

    def test_loopback_does_not_warn(self):
        try:
            log = start_server(7784, 8184, "--insecure-open-access")
            assert listeners(8184) == {"127.0.0.1"}, listeners(8184)
            assert "the metrics port listens on" not in log, log[-2000:]
        finally:
            stop_server(8184)


# ---------------------------------------------------------------------------
# A connection that sends nothing costs nothing and is closed
# ---------------------------------------------------------------------------


class TestSilentConnection:
    """A peer that opens the metrics port and sends nothing neither spins
    the server (a level-triggered EPOLLOUT registered on a connection that
    is reading would wake the loop on every pass) nor holds its connection
    slot past the idle timeout (10 s)."""

    BOLT, METRICS = 7785, 8185

    @classmethod
    def setup_class(cls):
        start_server(cls.BOLT, cls.METRICS, "--insecure-open-access")
        # The server, not the shell that started it: both carry the port.
        cls.pid = docker_exec(f"pgrep -f '^{pdb_env.bolt_bin_pattern()} .*metrics-port {cls.METRICS}'")
        assert cls.pid.isdigit(), f"not one server pid: {cls.pid!r}"
        assert "plexaridb-bolt" in docker_exec(f"readlink /proc/{cls.pid}/exe")

    @classmethod
    def teardown_class(cls):
        stop_server(cls.METRICS)

    def _ticks(self):
        return sum(int(x) for x in docker_exec(f"cat /proc/{self.pid}/stat").split()[13:15])

    def test_a_silent_connection_does_not_spin_the_server(self):
        docker_exec(f"(python3 -c 'import socket,time; s=socket.create_connection((\"127.0.0.1\",{self.METRICS})); "
                    f"time.sleep(4)' &) ; exit 0")
        time.sleep(0.5)
        before = self._ticks()
        time.sleep(2)
        used = self._ticks() - before
        assert used < 50, f"{used} CPU ticks in 2 s with one silent connection"

    def test_a_reset_connection_gives_its_descriptor_back(self):
        """A metrics connection its peer resets ends on an error event,
        and its descriptor is closed there: a descriptor left open on every
        reset would leave the server, in time, unable to accept."""
        def descriptors():
            return int(docker_exec(f"ls /proc/{self.pid}/fd | wc -l"))

        assert docker_curl_status("/health", port=self.METRICS) == "200"
        before = descriptors()
        docker_exec(
            "python3 -c 'import socket,struct\n"
            "for i in range(40):\n"
            f"    s=socket.create_connection((\"127.0.0.1\",{self.METRICS}))\n"
            "    s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack(\"ii\", 1, 0))\n"
            "    s.close()\n'")
        assert docker_curl_status("/health", port=self.METRICS) == "200"
        time.sleep(0.5)
        after = descriptors()
        assert after - before < 5, f"{before} descriptors before 40 resets, {after} after"

    def test_a_silent_connection_is_closed(self):
        out = docker_exec(
            "python3 -c 'import socket,time; s=socket.create_connection((\"127.0.0.1\","
            f"{self.METRICS})); s.settimeout(30); t=time.time(); b=s.recv(10); "
            "print(b == b\"\", round(time.time() - t))'", timeout=40)
        closed, seconds = out.split()
        assert closed == "True" and 9 <= int(seconds) <= 15, out
        assert docker_curl_status("/health", port=self.METRICS) == "200"


# ---------------------------------------------------------------------------
# The listener stays responsive beside Bolt work
# ---------------------------------------------------------------------------


class TestBesideBoltWork:
    """A burst of Bolt queries leaves /health and /metrics answering."""

    def test_health_and_metrics_after_a_bolt_burst(self):
        steps = bolt([f"RETURN {i} AS val" for i in range(10)])
        assert sum(s.startswith("pull: RECORD") for s in steps) == 10, steps
        assert docker_curl_status("/health") == "200"
        assert "plexaridb_up 1" in docker_curl("/metrics")


# ---------------------------------------------------------------------------
# Change capture is an optional module
# ---------------------------------------------------------------------------


class TestChangeCaptureOptIn:
    """A default install has no change log and its graph writes log nothing;
    PDB_OPTIONAL_MODULES=cdc turns it on, and a Cypher write is logged.
    The tests run in order on one database."""

    DB = "w470_optin"
    # the change log, its triggers on the graph tables, and its functions
    OBJECTS = ("SELECT (to_regclass('plexaridb.pdb_cdc_log') IS NOT NULL)::int || ',' || "
               "(SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'pdb_cdc%' AND tgrelid IN "
               " ('plexaridb.pdb_nodes'::regclass, 'plexaridb.pdb_edges_topology'::regclass)) || ',' || "
               "(SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace "
               " WHERE n.nspname = 'plexaridb' AND p.proname LIKE 'pdb_cdc%')")

    @classmethod
    def setup_class(cls):
        runtime_database(cls.DB)

    @classmethod
    def teardown_class(cls):
        psql(f"DROP DATABASE IF EXISTS {cls.DB} WITH (FORCE)", db="postgres")

    def test_a_default_install_has_no_change_log(self):
        assert psql(self.OBJECTS, db=self.DB) == "0,0,0"
        psql("SELECT plexaridb.pdb_cypher('CREATE (:W470Opt {k: 1})')", db=self.DB)
        assert psql(self.OBJECTS, db=self.DB) == "0,0,0"

    def test_the_switch_turns_it_on(self):
        load_runtime_modules(self.DB, optional="cdc")
        log, triggers, functions = psql(self.OBJECTS, db=self.DB).split(",")
        assert (log, triggers) == ("1", "5") and int(functions) > 5
        psql("SELECT plexaridb.pdb_cypher('CREATE (:W470Opt {k: 2})')", db=self.DB)
        assert psql("SELECT count(*) FROM plexaridb.pdb_cdc_log WHERE entity_type = 'W470Opt'",
                    db=self.DB) == "1"


# ---------------------------------------------------------------------------
# Source audits and the help text
# ---------------------------------------------------------------------------


class TestDNSSecurity:
    """No URL fetch or DNS resolution in the Cypher engine; TLS in the server;
    the pool validates its connections."""

    def _grep(self, *args):
        return subprocess.run(["grep", *args], capture_output=True, text=True, cwd=REPO_ROOT)

    def test_no_http_url_fetch_in_cypher(self):
        assert self._grep("-rE", "curl_easy|libcurl|http_get|wget|fetch_url|urlopen",
                          "src/query/cypher/").returncode != 0

    def test_no_dns_resolution_in_extension(self):
        assert self._grep("-rE", "gethostbyname|getaddrinfo|resolve.*host",
                          "src/query/cypher/").returncode != 0

    def test_tls_support_in_bolt(self):
        assert self._grep("-E", "ServerConfig::builder_with_provider|with_single_cert",
                          "bolt/src/tls.rs").returncode == 0

    def test_pool_validates_connection(self):
        # a connection is taken back only after its reset proves it open and clean
        assert self._grep("-E", "is_closed\\(\\)|role_reset\\(c\\)",
                          "bolt/src/pool.rs").returncode == 0


class TestTLSConfiguration:
    """The help text documents the TLS options, the metrics port's own TLS and
    their environment variables."""

    def setup_method(self):
        self.help = docker_exec(f"cd /plexaridb && {BOLT_BIN} --help 2>&1 || true")

    @pytest.mark.parametrize("text", [
        "--tls-ca", "--tls-ciphers", "--tls-min-version", "--tls-client-auth",
        "BOLT_TLS_CA", "BOLT_TLS_CIPHERS", "BOLT_TLS_MIN_VERSION", "BOLT_TLS_CLIENT_AUTH",
        "--metrics-tls-cert", "--metrics-tls-key", "--metrics-tls-ca",
        "PLEXARIDB_METRICS_BIND_ADDRESS",
    ])
    def test_help_documents(self, text):
        assert text in self.help
