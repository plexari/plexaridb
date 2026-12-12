#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-module-tests.sh -- every function a runtime module defines is named
# by a test.
#
# WHY THIS EXISTS
#
# sql/modules/ (the default modules, and the optional ones the regress
# template also loads) is surface a user can call.  A function there that
# no test names ships unexercised: nothing notices when it stops working,
# and nothing argues for keeping it.
#
# A test names a function when its name appears as a word in a test
# source: test/sql, test/isolation/specs, test/tap, test/bolt,
# test/differential, test/fastpath, test/*.py and drivers/python/tests.
# A Cypher call apoc.coll.sum names apoc_coll_sum, the SQL function it
# reaches.  Expected output does not count: it only echoes the test.
#
# THE BASELINE ONLY SHRINKS
#
# scripts/ci/module-tests-baseline.txt lists the module functions no test
# names today.  This rule fails when
#   - a module function is named by no test and is not in the baseline:
#     new surface ships with its test;
#   - a baseline entry is named by a test now, or no module defines it:
#     the entry is no longer needed, so take it out in the same change;
#   - the baseline holds an entry its committed copy does not (origin/main,
#     else HEAD, else the index): an untested function is not added to it.
#
# WHAT IT CANNOT SEE
#
# A name in a test is not an assertion about the function: a test that
# only mentions it, in a comment or a smoke query, passes this rule.  It
# holds the floor (every function has a test that reaches it by name), not
# the quality of that test.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob, os, re, subprocess, sys

BASELINE = "scripts/ci/module-tests-baseline.txt"
DEF = re.compile(r"^\s*CREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE|AGGREGATE)\s+"
                 r"(?:\w+\.)?(\w+)\s*\(", re.I | re.M)

modules = sorted(glob.glob("sql/modules/**/*.sql", recursive=True))
defined = {}
for path in modules:
    text = re.sub(r"--[^\n]*", "", open(path, encoding="utf-8", errors="replace").read())
    for m in DEF.finditer(text):
        defined.setdefault(m.group(1).lower(), path)

tests = []
for pat in ("test/sql/*.sql", "test/isolation/specs/*.spec", "test/tap/**/*",
            "test/bolt/*", "test/differential/**/*", "test/fastpath/*",
            "test/*.py", "drivers/python/tests/**/*.py"):
    tests += [f for f in glob.glob(pat, recursive=True) if os.path.isfile(f)]
named = set()
for path in tests:
    text = open(path, encoding="utf-8", errors="replace").read().lower()
    named.update(re.findall(r"[a-z_][a-z0-9_]*", text))
    named.update(d.replace(".", "_") for d in re.findall(r"\b[a-z_]\w*(?:\.\w+)+", text))

if len(modules) < 10 or len(defined) < 500 or len(tests) < 100:
    print(f"check-module-tests: the tree looks empty to this rule ({len(modules)} module files, "
          f"{len(defined)} functions, {len(tests)} test files): a glob broke")
    sys.exit(1)

baseline = set()
for line in open(BASELINE, encoding="utf-8"):
    line = line.split("#", 1)[0].strip()
    if line:
        baseline.add(line)

def git(*a):
    return subprocess.run(["git", *a], capture_output=True, text=True)

def entries(text):
    return {l.split("#", 1)[0].strip() for l in text.split("\n")} - {""}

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

untested = {n for n in defined if n not in named}
bad = []
if ref is not None:
    for n in sorted(baseline - ref):
        bad.append(f"  {BASELINE}: {n} is new to the baseline, which only shrinks")
for n in sorted(untested - baseline):
    bad.append(f"  {defined[n]}: {n} is named by no test -- add its test with it")
for n in sorted(baseline - untested):
    why = "a test names it now" if n in defined else "no module defines it"
    bad.append(f"  {BASELINE}: {n} -- {why}; take the entry out")
if bad:
    print("check-module-tests: a module function without a test, or a baseline entry no longer needed:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-module-tests: OK ({len(defined)} module functions; {len(defined) - len(untested)} "
      f"named by a test, {len(untested)} in the baseline, which only shrinks)")
PY
