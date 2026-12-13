#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Run every SQL and Cypher example of the docs site's pages.

A page's examples are what a reader pastes first, and nothing ran them:
the tutorials could stop working with every test green.  This runs every
```sql and ```cypher block of the pages below, in order, page by page, each
page on a fresh default install (scripts/init_database.sh, cloned per page)
in the dev container, and fails on any block that fails:

  - a page's blocks run in one psql session, as a reader pastes them one
    after another into one psql, so a SET in one block holds in the next;
    a block fails when any statement in it raises an error;
  - a ```cypher block is split into statements at blank lines and each runs
    through pdb_cypher() in that session;
  - a comment right after a statement that holds a JSON object is a row the
    statement returns (its one column: pdb_cypher's jsonb row), and the
    statement must return exactly the rows shown, in order; "-- ..." after
    them means more rows follow.

Every page under docs/src/content/docs, run or not, is also read for two
mistakes that would pass silently:

  - a "--" comment in a ```cypher block: Cypher's comment is "//", so a
    reader who pastes the block into a Cypher client gets a syntax error;
  - a comment that starts with "{" and is not JSON: it reads as an expected
    row, and the harness would skip it unchecked.

A block that cannot run as written says so in a marker, an HTML comment on
the line before its fence, and the harness checks the marker's claim:

  <!-- example: error <text> -->         the block fails, with <text> in the
                                         error
  <!-- example: not-runnable <why> -->   the block fails as written (a
                                         fragment, a template, a file or a
                                         service the install does not have)
  <!-- example: needs extension <name> --> the block needs that extension,
                                         which a default install does not
                                         create: created, then run.  On a
                                         server that does not have the
                                         extension the block is not run, and
                                         the output names it
  <!-- example: signature -->            the block is a function's signature,
                                         not a statement: the function exists
                                         in a default install, and each
                                         parameter and result column it names
                                         is one the function has
  <!-- example: cleanup -->              the block removes what the page made:
                                         run on its page, and skipped where
                                         another page runs this one first
  <!-- example: needs roles -->          the block creates or grants roles,
                                         which are the whole server's: it must
                                         hold a role statement, and is not run
  <!-- example: needs module <name> -->  the block needs that optional module
                                         (sql/modules/optional/<name>.sql):
                                         loaded, then run

A page that builds on another page's data says so in prose and in a
directive anywhere on the page:

  <!-- examples: after <page> -->        that page's examples run first, in
                                         this page's database (their own
                                         failures are reported on that page)
  <!-- examples: bare -->                the page installs PlexariDB itself:
                                         its database is a plain one, with no
                                         extension and the default search_path

A runnable block that creates the plexaridb extension must be on a bare
page: on an installed database it does nothing, so a broken install step
around it would pass.

  check_examples.py              every page
  check_examples.py <page>...    those pages (paths under docs/src/content/docs)
"""
import argparse
import glob
import json
import os
import re
import subprocess
import sys
import uuid

import psycopg2

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import pdb_env  # noqa: E402  the dev container, one way for every runner

CONTENT = os.path.join(ROOT, "docs", "src", "content", "docs")
SECTIONS = ["getting-started", "use-cases", "concepts", "cypher", "hybrid",
            "protocols", "tutorials", "performance", "operations", "contributing"]
ROLE_STMT = re.compile(r"\b(CREATE|ALTER|DROP)\s+(ROLE|USER)\b|\bGRANT\b[^;]*\bTO\b", re.I)
AFTER = re.compile(r"<!--\s*examples:\s*after\s+(\S+)\s*-->")
BARE = re.compile(r"<!--\s*examples:\s*bare\s*-->")
CREATES_EXT = re.compile(r"\bCREATE\s+EXTENSION\s+(IF\s+NOT\s+EXISTS\s+)?\"?plexaridb\"?\s*(;|\s|$)", re.I)
# The extensions the server could create (pg_available_extensions), read
# once in main(), and the blocks left out because theirs is not among them.
# The enterprise extension is built from a repository of its own: on a
# server without it the pages that show it are checked for everything
# else, and each block not run is named, so that a run which checked
# fewer blocks says so.
AVAILABLE_EXT = set()
NOT_RUN = []

MARKER = re.compile(r"<!--\s*example:\s*(error|not-runnable|needs|cleanup|signature)\s*(.*?)\s*-->\s*$")


def pages():
    out = [os.path.join(CONTENT, "index.mdx")]
    for s in SECTIONS:
        out += sorted(glob.glob(os.path.join(CONTENT, s, "*.md")) + glob.glob(os.path.join(CONTENT, s, "*.mdx")))
    return out


def blocks(path):
    """(line, lang, body, marker) for each sql/cypher fence, in order."""
    lines = open(path, encoding="utf-8").read().split("\n")
    out, i = [], 0
    while i < len(lines):
        m = re.match(r"^```(\w+)", lines[i])
        if not m:
            i += 1
            continue
        lang, start = m.group(1), i
        j = i + 1
        while j < len(lines) and not lines[j].startswith("```"):
            j += 1
        if lang in ("sql", "cypher"):
            k = start - 1
            while k >= 0 and not lines[k].strip():
                k -= 1
            mk = MARKER.search(lines[k]) if k >= 0 else None
            out.append((start + 1, lang, "\n".join(lines[start + 1:j]),
                        (mk.group(1), mk.group(2)) if mk else None))
        i = j + 1
    return out


def lint_fences(path):
    """The mistakes in a page's fences that running it would not catch."""
    rel, out = os.path.relpath(path, CONTENT), []
    for line, lang, body, _marker in blocks(path):
        for n, text in enumerate(body.split("\n"), start=line + 1):
            s = text.strip()
            if lang == "cypher" and s.startswith("--"):
                out.append(f"{rel}:{n}: a '--' comment in a cypher block; Cypher comments are '//'")
            if s.startswith("//") or s.startswith("--"):
                c = s[2:].strip()
                if c.startswith("{"):
                    try:
                        json.loads(c)
                    except ValueError:
                        out.append(f"{rel}:{n}: a comment that starts with '{{' and is not JSON: "
                                   f"it would go unchecked as an expected row")
    return out


def all_pages():
    return sorted(glob.glob(os.path.join(CONTENT, "**", "*.md"), recursive=True)
                  + glob.glob(os.path.join(CONTENT, "**", "*.mdx"), recursive=True))


def prerequisites(path, seen=None):
    """The pages a page's examples run after, earliest first."""
    seen = seen if seen is not None else {path}
    out = []
    for m in AFTER.finditer(open(path, encoding="utf-8").read()):
        dep = os.path.join(CONTENT, m.group(1))
        if not os.path.exists(dep):
            raise SystemExit(f"check_examples: FAIL: {os.path.relpath(path, CONTENT)} runs after "
                             f"{m.group(1)}, which is no page")
        if dep in seen:
            continue
        seen.add(dep)
        out += prerequisites(dep, seen) + [dep]
    return out


def psql(container, db, sql):
    p = subprocess.run(["docker", "exec", "-i", container, "psql", "-X", "-q", "-U", "postgres",
                        "-d", db, "-v", "ON_ERROR_STOP=1", "-f", "-"],
                       input=sql, capture_output=True, text=True, timeout=600)
    return p.returncode, p.stderr.strip()


ELIDED = "..."   # a "-- ..." comment after rows: more rows follow


def rows_match(want, got):
    """The rows a page shows against the rows returned; shown rows ending in
    "..." need only be the first ones."""
    if want and want[-1] == ELIDED:
        return got[:len(want) - 1] == want[:-1] and len(got) >= len(want) - 1
    return got == want


def cypher_statements(body):
    """(statement, [expected rows]) split at blank lines; comments are // or
    --, and a comment holding a JSON object is an expected row."""
    out = []
    for chunk in re.split(r"\n\s*\n", body):
        stmt, rows = [], []
        for line in chunk.split("\n"):
            s = line.strip()
            if s.startswith("//") or s.startswith("--"):
                text = s[2:].strip()
                if text == "..." and rows:
                    rows.append(ELIDED)
                elif text.startswith("{"):
                    try:
                        rows.append(json.loads(text))
                    except ValueError:
                        pass
                continue
            stmt.append(line)
        q = "\n".join(stmt).strip().rstrip(";").strip()
        if q:
            out.append((q, rows))
    return out


def sql_statements(body):
    """(statement, [expected rows]): split at a ';' ending a line outside
    quotes and dollar quotes; a '-- {...}' comment after a statement is a
    row it returns."""
    out, cur, in_str, in_dollar = [], [], False, False
    for line in body.split("\n"):
        s = line.strip()
        if not cur and s.startswith("--"):
            text = s[2:].strip()
            if text == "..." and out and out[-1][1]:
                out[-1][1].append(ELIDED)
            elif text.startswith("{") and out:
                try:
                    out[-1][1].append(json.loads(text))
                except ValueError:
                    pass
            continue
        if not cur and not s:
            continue
        cur.append(line)
        code = line if in_str else line.split("--")[0]
        if code.count("$$") % 2:
            in_dollar = not in_dollar
        if not in_dollar and code.count("'") % 2:
            in_str = not in_str
        if not in_dollar and not in_str and code.rstrip().endswith(";"):
            out.append(("\n".join(cur), []))
            cur = []
    if cur:
        out.append(("\n".join(cur), []))
    return out


def script_for(lang, body, tag):
    """The psql text that runs one block in the page's session.  Each
    statement whose rows the page shows prints them, one jsonb row a line,
    between @@ROWS/@@END markers on stdout; the block starts with a @@BLOCK
    marker on stderr, so an error is the block's that the last marker names."""
    out = [f"\\warn @@BLOCK {tag}@@"]
    if lang == "cypher":
        stmts = [(f"SELECT * FROM pdb_cypher($cyq${q}$cyq$);", want) for q, want in cypher_statements(body)]
        stmts = [(q, w if w else None) for q, w in stmts]
    elif any(re.match(r"\s*--\s*\{", l) for l in body.split("\n")):
        stmts = [(q, w if w else None) for q, w in sql_statements(body)]
    else:
        # A lone ";" sends a statement the block left open (a fragment
        # fails then, as it should) and is a no-op after a complete one.
        return "\n".join(out + [body, ";", ""]), []
    checks = []
    for k, (q, want) in enumerate(stmts):
        if want is None:
            out.append(q)
            continue
        key = f"{tag}.{k}"
        checks.append((key, q, want))
        out += ["\\pset tuples_only on", "\\pset format unaligned",
                f"\\echo @@ROWS {key}@@", q, f"\\echo @@END {key}@@",
                "\\pset tuples_only off", "\\pset format aligned"]
    return "\n".join(out + [";", ""]), checks


def run_session(container, db, script):
    p = subprocess.run(["docker", "exec", "-i", container, "psql", "-X", "-q", "-U", "postgres",
                        "-d", db, "-v", "ON_ERROR_STOP=0", "-f", "-"],
                       input=script, capture_output=True, text=True, timeout=1800)
    errors, tag = {}, None
    for line in p.stderr.split("\n"):
        m = re.match(r"@@BLOCK (\S+)@@$", line.strip())
        if m:
            tag = m.group(1)
            continue
        if tag is not None and (errors.get(tag) or "ERROR:" in line):
            if errors.get(tag) is None and "ERROR:" not in line:
                continue
            errors[tag] = (errors.get(tag, "") + "\n  " + line).strip() if len(errors.get(tag, "")) < 2000 else errors[tag]
    rows, key = {}, None
    for line in p.stdout.split("\n"):
        m = re.match(r"@@(ROWS|END) (\S+)@@$", line.strip())
        if m:
            key = m.group(2) if m.group(1) == "ROWS" else None
            if key:
                rows[key] = []
            continue
        if key and line.strip():
            try:
                rows[key].append(json.loads(line))
            except ValueError:
                rows[key].append(line)
    return errors, rows


SIGNATURES = {}   # name -> [(arguments, result)] of a default install


def check_signature(body):
    """None when the signature matches a function of a default install."""
    m = re.match(r"\s*(?:--[^\n]*\n\s*)*([a-z_][a-z0-9_]*)\s*\(", body)
    if not m:
        return "it names no function"
    name = m.group(1)
    if name not in SIGNATURES:
        return f"{name} is not a function a default install defines"
    code = re.sub(r"--[^\n]*", "", body)
    head, _, tail = code.partition("RETURNS")
    params = re.findall(r"[(,]\s*([a-z_][a-z0-9_]*)\s+[A-Za-z]", head[head.index("("):])
    cols = re.findall(r"[(,]\s*([a-z_][a-z0-9_]*)\s+[A-Za-z]", tail)
    for args, result in SIGNATURES[name]:
        argnames = set(re.findall(r"(?:^|,\s*)(?:(?:IN|OUT|INOUT|VARIADIC)\s+)?([a-z_][a-z0-9_]*)\s", args))
        colnames = set(re.findall(r"[(,]\s*([a-z_][a-z0-9_]*)\s", result))
        if set(params) <= argnames and set(cols) <= colnames:
            return None
    return (f"no {name} has the parameters {params} and result columns {cols}; "
            f"it has {SIGNATURES[name]}")


def check_page(container, template, ip, path, default_ext):
    rel = os.path.relpath(path, CONTENT)
    bs = blocks(path)
    if not bs:
        return 0, []
    db = f"docs_ex_{uuid.uuid4().hex[:8]}"
    fails = []
    bare = bool(BARE.search(open(path, encoding="utf-8").read()))
    if bare and prerequisites(path):
        return len(bs), [f"{rel}: a bare page runs after no other page"]
    if not bare:
        for line, lang, body, marker in bs:
            if lang == "sql" and marker is None and CREATES_EXT.search(body):
                fails.append(f"{rel}:{line}: creates the plexaridb extension on an installed database, "
                             f"where it does nothing: mark the page <!-- examples: bare -->")
    subprocess.run(["docker", "exec", container, "psql", "-X", "-q", "-U", "postgres", "-c",
                    f'CREATE DATABASE {db}' + ('' if bare else f' TEMPLATE {template}')],
                   check=True, capture_output=True)
    try:
        if not bare:
            psql(container, "postgres", f'ALTER DATABASE {db} SET search_path = plexaridb, public, pg_catalog;')
        parts, checks, expect = [], [], {}
        for d, before in enumerate(prerequisites(path)):
            for i, (_line, lang, body, marker) in enumerate(blocks(before)):
                if marker is None:
                    parts.append(script_for(lang, body, f"pre{d}.{i}")[0])
        for line, lang, body, marker in bs:
            where = f"{rel}:{line}"
            if marker and marker[0] == "cleanup":
                marker = None
            if marker and marker[0] == "signature":
                err = check_signature(body)
                if err:
                    fails.append(f"{where}: signature: {err}")
                continue
            if marker and marker[0] == "needs":
                kind, _, name = marker[1].partition(" ")
                name = name.strip()
                if kind == "roles":
                    if not ROLE_STMT.search(body):
                        fails.append(f"{where}: says it needs roles, and holds no CREATE/ALTER/DROP ROLE or GRANT ... TO")
                    continue
                if kind == "extension":
                    if name in default_ext:
                        fails.append(f"{where}: says it needs extension {name}, which a default install creates")
                        continue
                    if name not in AVAILABLE_EXT:
                        NOT_RUN.append(f"{where}: needs extension {name}, which this server does not have")
                        continue
                    parts.append(f'CREATE EXTENSION IF NOT EXISTS "{name}";\n')
                elif kind == "module":
                    f = os.path.join(ROOT, "sql", "modules", "optional", f"{name}.sql")
                    if not os.path.exists(f):
                        fails.append(f"{where}: needs module {name}, and there is no sql/modules/optional/{name}.sql")
                        continue
                    r = subprocess.run(["bash", os.path.join(ROOT, "scripts", "load_runtime_modules.sh"),
                                        container, db], env=dict(os.environ, PDB_OPTIONAL_MODULES=name),
                                       capture_output=True, text=True)
                    if r.returncode != 0:
                        fails.append(f"{where}: loading module {name} failed: {r.stderr or r.stdout}")
                        continue
                else:
                    fails.append(f"{where}: unknown marker 'needs {marker[1]}'")
                    continue
                marker = None
            text, chk = script_for(lang, body, str(line))
            parts.append(text)
            checks += [(line, key, q, want) for key, q, want in chk]
            expect[str(line)] = (where, lang, marker)
        errors, rows = run_session(container, db, "\n".join(parts))
        for tag, (where, lang, marker) in expect.items():
            err = errors.get(tag)
            if marker is None:
                if err:
                    fails.append(f"{where}: {lang} block failed:\n  {err}")
            elif marker[0] == "error":
                if not err:
                    fails.append(f"{where}: marked to fail with '{marker[1]}', and it runs")
                elif marker[1] not in err:
                    fails.append(f"{where}: marked to fail with '{marker[1]}', and it fails otherwise:\n  {err}")
            elif marker[0] == "not-runnable":
                if not err:
                    fails.append(f"{where}: marked not runnable ({marker[1]}), and it runs: drop the marker")
        for line, key, q, want in checks:
            if errors.get(str(line)):
                continue
            got = rows.get(key, [])
            if not rows_match(want, got):
                fails.append(f"{rel}:{line}: {q.strip()[:300]}\n  the page shows {json.dumps(want)}\n"
                             f"  it returns    {json.dumps(got, default=str)}")
    finally:
        subprocess.run(["docker", "exec", container, "psql", "-X", "-q", "-U", "postgres", "-c",
                        f"DROP DATABASE IF EXISTS {db} WITH (FORCE)"], capture_output=True)
    return len(bs), fails


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("pages", nargs="*")
    args = ap.parse_args()
    todo = [os.path.join(CONTENT, p) for p in args.pages] if args.pages else pages()
    linted = todo if args.pages else all_pages()
    container = pdb_env.container()
    ip = subprocess.run(["docker", "inspect", "-f",
                         "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", container],
                        check=True, capture_output=True, text=True).stdout.strip()
    template = f"docs_ex_tpl_{uuid.uuid4().hex[:8]}"
    r = subprocess.run(["docker", "exec", container, "bash", "/plexaridb/scripts/init_database.sh", template],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print(f"check_examples: FAIL: init_database.sh {template}: {r.stderr or r.stdout}")
        return 1
    try:
        conn = psycopg2.connect(f"host={ip} port=5432 dbname={template} user=postgres password=postgres")
        cur = conn.cursor()
        cur.execute("SELECT extname FROM pg_extension")
        default_ext = {r[0] for r in cur.fetchall()}
        cur.execute("SELECT name FROM pg_available_extensions")
        AVAILABLE_EXT.update(r[0] for r in cur.fetchall())
        cur.execute("SELECT p.proname, pg_get_function_arguments(p.oid), pg_get_function_result(p.oid)"
                    " FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace"
                    " WHERE n.nspname = 'plexaridb'")
        for name, args, result in cur.fetchall():
            SIGNATURES.setdefault(name, []).append((args, result or ""))
        conn.close()
        total, fails = 0, []
        for p in linted:
            fails += lint_fences(p)
        for p in todo:
            n, f = check_page(container, template, ip, p, default_ext)
            total += n
            fails += f
            print(f"  {os.path.relpath(p, CONTENT)}: {n} blocks, {len(f)} failing", flush=True)
    finally:
        subprocess.run(["docker", "exec", container, "psql", "-X", "-q", "-U", "postgres", "-c",
                        f"DROP DATABASE IF EXISTS {template} WITH (FORCE)"], capture_output=True)
    for f in fails:
        print(f)
    if fails:
        print(f"check_examples: FAIL: {len(fails)} of {total} blocks")
        return 1
    for n in NOT_RUN:
        print(f"not run: {n}")
    not_run = f"; {len(NOT_RUN)} not run for want of an extension" if NOT_RUN else ""
    print(f"check_examples: OK ({total} blocks on {len(todo)} pages{not_run})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
