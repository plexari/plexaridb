#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Run the README's "Try it" examples and compare their commented results.

The README's front page is the first code a visitor runs, and nothing ran
it: its SQL, Cypher and Python could stop working with every test green.
This runs every ```sql block of the "## Try it" section in order, in one
session, and its ```python block through the Neo4j driver, against a fresh
database:

  check_readme.py                 a fresh database in the dev container
                                  (pdb_env.container(): PDB_CONTAINER) and
                                  a Bolt server of its own on that database;
                                  dropped afterwards.  The gate runs this.
  check_readme.py --fresh-volume  a stack of its own from docker-compose.yml
                                  alone (no override file), on a new volume,
                                  started by `docker compose up` as the README
                                  offers; taken down with its volume afterwards.
  check_readme.py --image IMAGE   the README's own `docker run` command, with
                                  IMAGE in place of the published image and
                                  its own name and host ports; removed with
                                  its volume afterwards.

A comment right after a statement is its expected result when it reads as
one: a JSON value (one jsonb row), cells separated by " | " (one row; several
lines are several rows, in order), or "the same query now returns X" (the
last query that returned rows, run again, returns X).  Any other comment is
prose.  In the Python block, a "# <value>" comment on the print line is the
expected output.
"""
import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time
import uuid

import psycopg2

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import pdb_env  # noqa: E402  the dev container, one way for every runner
README = os.path.join(ROOT, "README.md")
BOLT_PORT_IN_CONTAINER = 7699


def fail(msg):
    print(f"check_readme: FAIL: {msg}")
    sys.exit(1)


def try_it_blocks():
    text = open(README, encoding="utf-8").read()
    start = text.find("\n## Try it\n")
    if start < 0:
        fail('README has no "## Try it" section')
    end = text.find("\n## ", start + 1)
    section = text[start:end if end > 0 else len(text)]
    blocks = re.findall(r"```(\w+)\n(.*?)```", section, re.S)
    sql = [b for lang, b in blocks if lang == "sql"]
    py = [b for lang, b in blocks if lang == "python"]
    if not sql or len(py) != 1:
        fail(f'"## Try it" should hold SQL blocks and one Python block; found {len(sql)} and {len(py)}')
    return sql, py[0]


def expectation(comment):
    """The expected result a comment states, or None for prose."""
    m = re.match(r"the same query now returns (.+)$", comment)
    if m:
        return ("rerun", m.group(1))
    if comment[:1] in "{[":
        try:
            return ("json", json.loads(comment))
        except ValueError:
            return None
    if " | " in comment:
        return ("cells", [c.strip() for c in comment.split(" | ")])
    return None


def statements(block):
    """(statement, [expectations]) in order, splitting on a ';' that ends a
    line outside dollar quotes."""
    out, cur, in_dollar = [], [], False
    for line in block.splitlines():
        stripped = line.strip()
        if not cur and stripped.startswith("--"):
            exp = expectation(stripped[2:].strip())
            if exp is not None and out:
                out[-1][1].append(exp)
            continue
        if not cur and not stripped:
            continue
        cur.append(line)
        if line.count("$$") % 2:
            in_dollar = not in_dollar
        if not in_dollar and stripped.endswith(";"):
            out.append(("\n".join(cur), []))
            cur = []
    if cur:
        fail(f"an unterminated statement in a SQL block:\n{chr(10).join(cur)}")
    return out


def cell(v):
    if isinstance(v, (dict, list)):
        return json.dumps(v)
    return str(v)


def check_rows(stmt, exps, rows):
    shown = [e for e in exps if e[0] != "rerun"]
    if not shown:
        return
    if len(rows) != len(shown):
        fail(f"{len(rows)} rows where the README shows {len(shown)}:\n{stmt}\ngot: {rows}")
    for (kind, want), row in zip(shown, rows):
        if kind == "json":
            if len(row) != 1 or row[0] != want:
                fail(f"the README shows {json.dumps(want)}:\n{stmt}\ngot: {row}")
        elif [cell(v) for v in row] != want:
            fail(f"the README shows {' | '.join(want)}:\n{stmt}\ngot: {' | '.join(cell(v) for v in row)}")


def run_sql(blocks, dsn):
    conn = psycopg2.connect(dsn)
    conn.autocommit = True  # the README's own BEGIN/ROLLBACK delimit its transaction
    cur = conn.cursor()
    last_query = None
    count = 0
    for block in blocks:
        for stmt, exps in statements(block):
            try:
                cur.execute(stmt)
            except psycopg2.Error as e:
                fail(f"{stmt}\nraised: {e}")
            count += 1
            rows = cur.fetchall() if cur.description else []
            check_rows(stmt, exps, rows)
            for kind, want in exps:
                if kind != "rerun":
                    continue
                if last_query is None:
                    fail(f'"the same query now returns" with no query before it:\n{stmt}')
                cur.execute(last_query)
                got = cur.fetchall()
                exp = expectation(want)
                if exp is None or exp[0] == "rerun":
                    fail(f'cannot read the expected value "{want}"')
                check_rows(last_query, [exp], got)
            if cur.description:
                last_query = stmt
    conn.close()
    return count


def run_python(block, bolt_url):
    m = re.search(r"^\s*print\(.*\)\s+#\s*(.+)$", block, re.M)
    if not m:
        fail('the Python block has no "# <expected output>" comment on its print line')
    want = m.group(1).strip()
    urls = set(re.findall(r"bolt://[^\"']+", block))
    if len(urls) != 1:
        fail(f"the Python block should name one Bolt URL; it names {sorted(urls)}")
    code = block.replace(urls.pop(), bolt_url)
    p = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        fail(f"the Python block failed:\n{p.stderr}")
    got = p.stdout.strip()
    if got != want:
        fail(f"the Python block printed {got!r}; the README shows {want!r}")


def sh(*cmd, check=True, **kw):
    return subprocess.run(list(cmd), check=check, capture_output=True, text=True, **kw)


def container_ip(name):
    return sh("docker", "inspect", "-f",
              "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", name).stdout.strip()


def wait_bolt(host, port, deadline):
    import socket
    while time.time() < deadline:
        try:
            socket.create_connection((host, port), timeout=1).close()
            return
        except OSError:
            time.sleep(0.5)
    fail(f"no Bolt server answered on {host}:{port}")


def in_dev_container(sql, py):
    container = pdb_env.container()
    db = f"readme_check_{uuid.uuid4().hex[:8]}"
    pidfile = f"/tmp/{db}.bolt.pid"
    ip = container_ip(container)
    try:
        r = sh("docker", "exec", container, "bash", "/plexaridb/scripts/init_database.sh", db, check=False)
        if r.returncode != 0:
            fail(f"init_database.sh {db}: {r.stderr or r.stdout}")
        sh("docker", "exec", "-d", container, "sh", "-c",
           f"echo $$ > {pidfile}; exec /usr/local/bin/plexaridb-bolt"
           f" --port {BOLT_PORT_IN_CONTAINER} --bind-address 0.0.0.0"
           f" --metrics-port {BOLT_PORT_IN_CONTAINER + 1}"
           f" --pg-connstr 'dbname={db} host=/var/run/postgresql user=postgres'"
           f" --log-level warn --insecure-open-access")
        n = run_sql(sql, f"host={ip} port=5432 dbname={db} user=postgres password=postgres")
        wait_bolt(ip, BOLT_PORT_IN_CONTAINER, time.time() + 30)
        run_python(py, f"bolt://{ip}:{BOLT_PORT_IN_CONTAINER}")
        print(f"check_readme: OK ({n} SQL statements and the Bolt example, database {db} in {container})")
    finally:
        sh("docker", "exec", container, "sh", "-c",
           f"[ -f {pidfile} ] && kill $(cat {pidfile}) 2>/dev/null; rm -f {pidfile}", check=False)
        time.sleep(1)
        sh("docker", "exec", container, "psql", "-U", "postgres", "-qc",
           f"DROP DATABASE IF EXISTS {db} WITH (FORCE)", check=False)


def fresh_volume(sql, py):
    project = "pdb-readme-check"
    # The stack a reader gets has the compose file's defaults, so none of the
    # settings it reads from the environment is taken from the caller's.
    env = {k: v for k, v in os.environ.items() if not k.startswith("PDB_")}
    env.update(COMPOSE_PROJECT_NAME=project, PDB_CONTAINER=project,
               PDB_PORT="55434", PDB_BOLT_PORT="57687")
    compose = ["docker", "compose", "-f", os.path.join(ROOT, "docker-compose.yml"),
               "--env-file", os.devnull]
    try:
        r = subprocess.run(compose + ["up", "-d", "--build"], cwd=ROOT, env=env,
                           capture_output=True, text=True)
        if r.returncode != 0:
            fail(f"docker compose up: {r.stderr[-2000:]}")
        dsn = "host=localhost port=55434 dbname=plexaridb user=postgres password=postgres"
        deadline = time.time() + 300
        while True:
            try:
                c = psycopg2.connect(dsn)
                cur = c.cursor()
                cur.execute("SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace"
                            " WHERE n.nspname = 'plexaridb' AND p.proname = 'pdb_hybrid_search'")
                ready = cur.fetchone()[0] > 0
                c.close()
                if ready:
                    break
            except psycopg2.Error:
                pass
            if time.time() > deadline:
                logs = sh("docker", "logs", "--tail", "40", project, check=False)
                fail(f"the fresh stack's plexaridb database was not ready in 300 s:\n{logs.stdout}{logs.stderr}")
            time.sleep(2)
        n = run_sql(sql, dsn)
        wait_bolt("localhost", 57687, time.time() + 30)
        run_python(py, "bolt://localhost:57687")
        print(f"check_readme: OK ({n} SQL statements and the Bolt example, a fresh volume from docker compose up)")
    finally:
        subprocess.run(compose + ["down", "-v"], cwd=ROOT, env=env, capture_output=True)


def docker_run_command(image, name, pg_port, bolt_port):
    """The README's `docker run`, changed only in its image, name and host
    ports, so that the options a reader copies are the ones tested."""
    text = open(README, encoding="utf-8").read()
    found = re.findall(r"^docker run (?:.*\\\n)*.*$", text, re.M)
    if len(found) != 1:
        fail(f"README should hold one `docker run` command; found {len(found)}")
    args = shlex.split(found[0].replace("\\\n", " "))
    changes = [(r"ghcr\.io/plexari/plexaridb", image), (r"plexaridb", name),
               (r"127\.0\.0\.1:\d+:5432", f"127.0.0.1:{pg_port}:5432"),
               (r"127\.0\.0\.1:\d+:7687", f"127.0.0.1:{bolt_port}:7687")]
    for pattern, new in changes:
        at = [i for i, a in enumerate(args) if re.fullmatch(pattern, a)]
        if len(at) != 1:
            fail(f"the README's `docker run` should have one argument {pattern}: {found[0]}")
        args[at[0]] = new
    return args


def published_image(sql, py, image):
    name = f"pdb-readme-image-{uuid.uuid4().hex[:8]}"
    try:
        r = sh(*docker_run_command(image, name, 55435, 57688), check=False)
        if r.returncode != 0:
            fail(f"docker run: {r.stderr}")
        start = time.time()
        # The Bolt server starts last, once the first init is over.
        while sh("docker", "exec", name, "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/7687", check=False).returncode:
            if time.time() > start + 120:
                logs = sh("docker", "logs", "--tail", "40", name, check=False)
                fail(f"the image was not ready in 120 s:\n{logs.stdout}{logs.stderr}")
            time.sleep(0.5)
        ready = time.time() - start
        n = run_sql(sql, "host=127.0.0.1 port=55435 dbname=plexaridb user=postgres password=postgres")
        run_python(py, "bolt://127.0.0.1:57688")
        print(f"check_readme: OK ({n} SQL statements and the Bolt example, {image}, ready in {ready:.1f} s)")
    finally:
        sh("docker", "rm", "-fv", name, check=False)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--fresh-volume", action="store_true")
    ap.add_argument("--image", metavar="IMAGE")
    args = ap.parse_args()
    sql, py = try_it_blocks()
    if args.fresh_volume:
        fresh_volume(sql, py)
    elif args.image:
        published_image(sql, py, args.image)
    else:
        in_dev_container(sql, py)


if __name__ == "__main__":
    main()
