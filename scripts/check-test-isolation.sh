#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-test-isolation.sh — every regress test runs alone, and every test
# file is run.
#
# In ONE shared database, a test's result depends on what ran before it:
# a test that wipes `pdb_nodes`, resets a sequence, or counts a whole
# table reaches every other test's rows, and many labels (`Person`, for
# one) are used across files, so even a label-scoped cleanup cannot be
# scoped to one test.  test/run_regress.sh clones a template database for
# every test, so a test's setup, cleanup, sequences and counts reach only
# itself; a dropped database gives its delta slot back at once, so the
# churn does not fill the slot pool.  This gate holds the properties that
# make that true:
#
#   1. run_regress.sh clones a fresh database per test, whether it runs
#      them one at a time or several at once: its one pg_regress call sits
#      in run_one(), after a DROP and a CREATE ... TEMPLATE of the database
#      it hands pg_regress, and every test reaches pg_regress through
#      run_one().  A runner that used one shared database would
#      bring every wipe and sequence reset in test/sql/ back into play at
#      once, silently.
#   2. Every test file is reachable by a schedule `run_regress.sh all`
#      reads (below).
#   3. Roles are the one thing a test creates that its database does not
#      hold: they are cluster-wide and outlive it.  A test's output must not
#      depend on whether an earlier run left one.  Every top-level `DROP
#      ROLE IF EXISTS` runs with client_min_messages at warning: its "does
#      not exist, skipping" NOTICE prints on a cluster no run has touched,
#      or after a run that dropped the role at its end, and not otherwise.
#      Every top-level `CREATE ROLE` follows a `DROP ROLE IF EXISTS` of the
#      same name in the file: else it fails where an earlier run stopped
#      part-way and left the role.  A role created inside a DO block
#      decides for itself and is not checked.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail=0

clone_problem=$(python3 - <<'PY'
import re
text = open("test/run_regress.sh").read()
m = re.search(r"^run_one\(\) \{\n(.*?)^\}", text, re.S | re.M)
if not m:
    print("no run_one() function")
    raise SystemExit
body = m.group(1)
drop = body.find("DROP DATABASE IF EXISTS $db")
create = body.find("CREATE DATABASE $db TEMPLATE $TEMPLATE")
reg = body.find("$REG ")
if min(drop, create, reg) < 0 or not drop < create < reg:
    print("run_one() does not drop and clone its database before pg_regress")
elif len(re.findall(r"\$REG\b", text)) != 1:
    print("pg_regress runs outside run_one()")
elif not re.search(r'for item in "\$\{shared\[@\]\}" "\$\{queue\[@\]\}"; do\s*\n\s*run_one ', text):
    print("the serial loop does not run each test through run_one()")
elif not re.search(r'while item=\$\(next_item\); \[ -n "\$item" \]; do\s*\n\s*run_one ', text):
    print("the parallel workers do not run each test through run_one()")
PY
)
if [ -n "$clone_problem" ]; then
    echo "FAIL: test/run_regress.sh no longer clones a database for each test"
    echo "      ($clone_problem)."
    echo "      Tests wipe, reset and count their database as their own; run in"
    echo "      one shared database they reach each other's rows."
    fail=1
else
    echo "OK: every regress test runs in a database cloned for it."
fi

# Every test file must be reachable by a schedule that `run_regress.sh all`
# reads.  An unscheduled test is not a watched test: an engine bug it
# would catch goes unseen for as long as the test stays out.
unreachable=$(python3 - <<'PY'
import glob, os, re
sched = set()
# the enterprise schedule runs where enterprise/ is present (run_regress.sh);
# the public tree carries neither it nor its tests (test/enterprise-only.txt)
names = ['main','hardening','extended','cypher_extra','algorithms','features']
if os.path.isdir('enterprise'):
    names.append('enterprise')
for name in names:
    p = f'test/schedule/{name}.schedule'
    if os.path.exists(p):
        for line in open(p):
            m = re.match(r'\s*test:\s*(\S.*)', line)
            if m:
                sched.update(m.group(1).split())
files = {os.path.basename(p)[:-4] for p in glob.glob('test/sql/*.sql')}
print(' '.join(sorted(files - sched)))
PY
)

# A test held out of every schedule, with the reason.  None is: every test
# runs in a database of its own, so none needs holding out for reading
# the database's whole store.
ALLOWED_UNSCHEDULED=""

for t in $unreachable; do
    if ! printf '%s\n' $ALLOWED_UNSCHEDULED | grep -cx "$t" >/dev/null; then
        echo "FAIL: $t is in test/sql/ but no schedule 'all' reads runs it."
        echo "      Schedule it, or add it to ALLOWED_UNSCHEDULED with the reason."
        fail=1
    fi
done

for t in $ALLOWED_UNSCHEDULED; do
    if ! printf '%s\n' $unreachable | grep -cx "$t" >/dev/null; then
        echo "FAIL: $t is listed as deliberately unscheduled but IS scheduled."
        echo "      Remove it from ALLOWED_UNSCHEDULED — a stale exemption hides"
        echo "      the next real one."
        fail=1
    fi
done

[ "$fail" -eq 0 ] && echo "OK: every test file is reachable by a schedule."

# 3. Cluster-wide role DDL whose output does not depend on an earlier run.
role_findings=$(python3 - <<'PY'
import glob, re

QUIET = {"warning", "error", "fatal", "panic"}

def blank(text):
    """Comments, quoted strings and dollar-quoted bodies blanked (newlines
    kept), so what remains is the file's top-level SQL."""
    out = []
    i, n = 0, len(text)
    while i < n:
        if text.startswith("--", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
        elif text[i] == "'":
            j = i + 1
            while j < n and not (text[j] == "'" and not text.startswith("''", j)):
                j += 2 if text.startswith("''", j) else 1
            j = min(j + 1, n)
        elif text[i] == "$" and re.match(r"\$([A-Za-z_][A-Za-z0-9_]*)?\$", text[i:]):
            tag = re.match(r"\$([A-Za-z_][A-Za-z0-9_]*)?\$", text[i:]).group(0)
            j = text.find(tag, i + len(tag))
            j = n if j < 0 else j + len(tag)
        elif text[i] == "\\":
            # A psql meta-command (\connect, a trailing \gset) runs to the
            # end of its line and ends the statement before it, as a
            # semicolon would: without one here, the statement after it
            # would be read as part of the one before.
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(";" + re.sub(r"[^\n]", " ", text[i + 1:j]))
            i = j
            continue
        else:
            out.append(text[i])
            i += 1
            continue
        out.append(re.sub(r"[^\n]", " ", text[i:j]))
        i = j
    return "".join(out)

def role_names(s):
    return {x.strip().strip('"').lower() for x in s.split(",") if x.strip()}

found = []
for path in sorted(glob.glob("test/sql/*.sql")):
    code = blank(open(path, encoding="utf-8", errors="replace").read())
    level = "notice"
    dropped = set()
    pos = 0
    for stmt in code.split(";"):
        line = code.count("\n", 0, pos + len(stmt) - len(stmt.lstrip())) + 1
        pos += len(stmt) + 1
        st = " ".join(stmt.split()).lower()
        m = re.match(r"set (?:session |local )?client_min_messages ?(?:=|to) ?'?(\w+)'?$", st)
        if m:
            level = m.group(1)
            continue
        if re.match(r"reset (?:client_min_messages|all)$", st):
            level = "notice"
            continue
        m = re.match(r"drop (?:role|user|group) if exists (.+)$", st)
        if m:
            dropped |= role_names(m.group(1))
            if level not in QUIET:
                found.append(f"{path}:{line}: DROP ROLE IF EXISTS prints whether an "
                             f"earlier run left the role -- set client_min_messages "
                             f"= warning around it")
            continue
        # CREATE USER MAPPING makes a server's credential, not a role.
        m = re.match(r'create (?:role|user(?! mapping\b)|group) ("[^"]+"|\w+)', st)
        if m and m.group(1).strip('"') not in dropped:
            found.append(f"{path}:{line}: CREATE ROLE {m.group(1)} fails where an "
                         f"earlier run stopped part-way and left it -- drop it IF "
                         f"EXISTS (quietly) first")
print("\n".join(found))
PY
)
if [ -n "$role_findings" ]; then
    echo "FAIL: a regress test's role DDL output depends on an earlier run (roles"
    echo "      are cluster-wide and outlive the test's database):"
    printf '%s\n' "$role_findings" | sed 's/^/        /'
    fail=1
else
    echo "OK: no regress test's role DDL output depends on an earlier run."
fi
exit "$fail"
