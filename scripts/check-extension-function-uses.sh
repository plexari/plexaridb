#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-extension-function-uses.sh -- every function the extension's schema
# layer defines has a caller or a test.
#
# THE CLASS
#
# A SQL function whose name appears nowhere but its own definition and
# the generated inventories (a cast helper left over from a feature that
# was dropped, a trigger function nothing attaches, a helper no code path
# or test reaches) is exercised by nothing, so nothing notices when it
# stops working, and it still ships as callable surface.
#
# THE RULE
#
# A function sql/extension/0*.sql defines is named outside its own
# statements (CREATE, COMMENT ON, GRANT, REVOKE, ALTER, DROP) by a tracked
# file that calls or tests it: other SQL, C, the drivers, tools, scripts,
# tests.  A Cypher call apoc.coll.sum names apoc_coll_sum.  These do not
# count, because they only list or echo a name: the generated inventories
# (sql/generated/), the bundled install script, expected output, the
# regress test plexaridb_role_reads_sweep (it names every function),
# scripts/check-rule-teeth.sh (it plants names to prove checks fail),
# both baselines, raw benchmark results, SQL comments (a whole line or
# the end of one), docs, the
# README, specs, the CHANGELOG and HISTORY.md.  The module functions have
# their own rule
# (check-module-tests.sh).
#
# THE BASELINE ONLY SHRINKS
#
# scripts/ci/extension-uses-baseline.list lists the functions that have no
# caller or test today; each is documented, so it is surface to test or
# remove.  The rule fails when
#   - a function with no caller or test is not in the baseline;
#   - a baseline entry has a caller or test now, or nothing defines it;
#   - the baseline holds an entry its committed copy does not (origin/main,
#     else HEAD, else the index): new surface ships with its caller or test.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob, re, subprocess, sys

BASELINE = "scripts/ci/extension-uses-baseline.list"
DEF = re.compile(r"^\s*CREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE|AGGREGATE)\s+"
                 r"(?:\w+\.)?(\w+)\s*\(", re.I | re.M)
OWN = re.compile(r"^\s*(?:CREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE|AGGREGATE)|"
                 r"COMMENT\s+ON\s+(?:FUNCTION|PROCEDURE|AGGREGATE)|GRANT|REVOKE|"
                 r"ALTER\s+(?:FUNCTION|PROCEDURE|EXTENSION)|DROP\s+(?:FUNCTION|PROCEDURE))", re.I)
SKIP = re.compile(r"^(?:docs/|README\.md$|specs/|CHANGELOG\.md$|HISTORY\.md$|sql/extension/versions/|"
                  r"sql/generated/|test/expected/|test/sql/plexaridb_role_reads_sweep\.sql$|"
                  r"bench/comparisons/results/|" + re.escape(BASELINE) + r"$|"
                  r"scripts/ci/module-tests-baseline\.txt$|scripts/check-rule-teeth\.sh$)")

SQL_TOKEN = re.compile(r"'(?:[^']|'')*'|--[^\n]*")

def drop_sql_comments(text):
    """The SQL text with every -- comment taken out, a whole line or the end
    of one, line breaks kept.  A -- inside a quoted string is text."""
    return SQL_TOKEN.sub(lambda m: "" if m.group(0).startswith("--") else m.group(0), text)

def git(*a):
    return subprocess.run(["git", *a], capture_output=True, text=True)

defined = {}
for path in sorted(glob.glob("sql/extension/0*.sql")):
    text = re.sub(r"--[^\n]*", "", open(path, encoding="utf-8", errors="replace").read())
    for m in DEF.finditer(text):
        defined.setdefault(m.group(1).lower(), path)
if len(defined) < 500:
    print(f"check-extension-function-uses: {len(defined)} functions found: a glob broke")
    sys.exit(1)

named = set()
for f in git("ls-files").stdout.split("\n"):
    if not f or SKIP.match(f):
        continue
    try:
        text = open(f, encoding="utf-8", errors="replace").read().lower()
    except (IsADirectoryError, FileNotFoundError):
        continue
    if f.endswith(".sql"):
        text = drop_sql_comments(text)
    for line in text.split("\n"):
        if OWN.match(line):
            continue
        named.update(re.findall(r"[a-z_][a-z0-9_]*", line))
        named.update(d.replace(".", "_") for d in re.findall(r"\b[a-z_]\w*(?:\.\w+)+", line))

def entries(text):
    return {l.split("#", 1)[0].strip() for l in text.split("\n")} - {""}

baseline = entries(open(BASELINE, encoding="utf-8").read())
# The committed copy: origin/main, else HEAD; in a tree with no commit (the
# teeth harness's copy), the index.  A commit without the file means the
# baseline is new: nothing to compare.
ref, commit = None, False
for rev in ("origin/main", "HEAD"):
    if git("rev-parse", "-q", "--verify", rev + "^{commit}").returncode == 0:
        commit = True
        r = git("show", f"{rev}:{BASELINE}")
        if r.returncode == 0:
            ref = entries(r.stdout)
        break
if not commit:
    r = git("show", f":{BASELINE}")
    if r.returncode == 0:
        ref = entries(r.stdout)

unused = {n for n in defined if n not in named}
bad = []
for n in sorted(unused - baseline):
    bad.append(f"  {defined[n]}: {n} has no caller or test -- land it with one, or remove it")
for n in sorted(baseline - unused):
    why = "it has a caller or test now" if n in defined else "nothing defines it"
    bad.append(f"  {BASELINE}: {n} -- {why}; take the entry out")
if ref is not None:
    for n in sorted(baseline - ref):
        bad.append(f"  {BASELINE}: {n} is new to the baseline, which only shrinks")
if bad:
    print("check-extension-function-uses: a schema-layer function without a caller or test, "
          "or a baseline entry that is new or no longer needed:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-extension-function-uses: OK ({len(defined)} functions; {len(unused)} in the "
      f"baseline, which only shrinks)")
PY
