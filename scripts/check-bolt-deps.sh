#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-bolt-deps.sh -- the Bolt server builds from the crates its owner
# approved, and theirs.
#
# THE CLASS
#
# Every crate the server links runs with its credentials and its client
# traffic.  One added for a convenience -- a direct dependency, a dev or
# build dependency, a git source -- brings its whole tree, unreviewed, and
# a lock file regenerated after it keeps that tree for every later build.
#
# WHAT IT CHECKS
#
# 1. bolt/Cargo.toml names no direct dependency (in [dependencies],
#    [dev-dependencies], [build-dependencies] or a [target.*] one) that
#    bolt/deps-approved.list does not list.
# 2. In bolt/Cargo.lock the server's own package depends on exactly the
#    listed crates, every other package is in the tree they reach, and
#    every package is from crates.io (no git or path source, no other
#    registry).
# 3. NOTICE names, at its locked version, every locked crate the server can
#    link on Linux, and no other: the lock's crates less those for other
#    platforms (Windows, WASI and wasm, Redox, Apple, UEFI by name, and any
#    crate only those depend on).
#
# Adding a crate to the list is the owner's call.  Pass a repository root
# to check another tree.  Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

CRATES_IO = "registry+https://github.com/rust-lang/crates.io-index"
problems = []

approved = set()
for line in open("bolt/deps-approved.list", encoding="utf-8"):
    line = line.split("#", 1)[0].strip()
    if line:
        approved.add(line)
if not approved:
    problems.append("bolt/deps-approved.list lists no crate")

# 1. Cargo.toml's direct dependencies
section = None
direct = set()
for raw in open("bolt/Cargo.toml", encoding="utf-8"):
    line = raw.split("#", 1)[0].strip()
    m = re.match(r"^\[(.+)\]$", line)
    if m:
        section = m.group(1).strip()
        # [dependencies.foo] names foo itself
        dm = re.match(r"^((target\..+\.)?(dev-|build-)?dependencies)\.(.+)$", section)
        if dm:
            direct.add(dm.group(4).strip('"'))
            section = None
        continue
    if section and re.match(r"^(target\..+\.)?(dev-|build-)?dependencies$", section):
        km = re.match(r'^"?([A-Za-z0-9_-]+)"?\s*=', line)
        if km:
            name = km.group(1)
            # package = "other" renames: the crate is the package
            pm = re.search(r'package\s*=\s*"([^"]+)"', line)
            direct.add(pm.group(1) if pm else name)
for name in sorted(direct - approved):
    problems.append(f"bolt/Cargo.toml depends on {name}, which bolt/deps-approved.list does not list")

# 2. Cargo.lock
packages = []
cur = None
for raw in open("bolt/Cargo.lock", encoding="utf-8"):
    line = raw.rstrip("\n")
    if line == "[[package]]":
        cur = {"deps": []}
        packages.append(cur)
        in_deps = False
        continue
    if cur is None:
        continue
    m = re.match(r'^(name|version|source) = "(.*)"$', line)
    if m:
        cur[m.group(1)] = m.group(2)
        continue
    if line.startswith("dependencies = ["):
        in_deps = True
        continue
    if in_deps:
        if line.strip() == "]":
            in_deps = False
        else:
            dm = re.match(r'^\s*"([^" ]+)', line)
            if dm:
                cur["deps"].append(dm.group(1))

by_name = {}
for p in packages:
    by_name.setdefault(p.get("name"), []).append(p)
roots = by_name.get("plexaridb-bolt", [])
if len(roots) != 1:
    problems.append("bolt/Cargo.lock has no single plexaridb-bolt package")
else:
    root = roots[0]
    have = set(root["deps"])
    for name in sorted(have - approved):
        problems.append(f"bolt/Cargo.lock: plexaridb-bolt depends on {name}, which is not approved")
    for name in sorted(approved - have):
        problems.append(f"bolt/Cargo.lock: plexaridb-bolt does not depend on approved {name}: "
                        f"take it off the list, or the lock is stale")
    seen, todo = set(), [d for d in root["deps"] if d in approved]
    while todo:
        name = todo.pop()
        if name in seen:
            continue
        seen.add(name)
        for p in by_name.get(name, []):
            todo.extend(p["deps"])
    for p in packages:
        name = p.get("name")
        if name == "plexaridb-bolt":
            if "source" in p:
                problems.append("bolt/Cargo.lock: plexaridb-bolt has a source")
            continue
        if name not in seen:
            problems.append(f"bolt/Cargo.lock holds {name} {p.get('version', '?')}, outside the "
                            f"approved crates' trees")
        if p.get("source") != CRATES_IO:
            problems.append(f"bolt/Cargo.lock: {name} {p.get('version', '?')} is not from crates.io "
                            f"({p.get('source', 'a path')})")

# 3. NOTICE
PLATFORM = re.compile(r"^(windows|wasi|wasm|js-sys$|web-sys$|r-efi$|redox|libredox$|objc2|wasite$|"
                      r"wit-bindgen)")
other = {p.get("name") for p in packages if PLATFORM.match(p.get("name", ""))}
dependents = {}
for p in packages:
    for d in p["deps"]:
        dependents.setdefault(d, set()).add(p.get("name"))
grew = True
while grew:
    grew = False
    for p in packages:
        n = p.get("name")
        if n in other or n == "plexaridb-bolt":
            continue
        ds = dependents.get(n, set())
        if ds and all(x in other for x in ds):
            other.add(n)
            grew = True
expected = {(p.get("name"), p.get("version")) for p in packages
            if p.get("name") not in other and p.get("name") != "plexaridb-bolt"}
notice = open("NOTICE", encoding="utf-8").read()
at = notice.find("The Bolt server (plexaridb-bolt)")
listed = set()
if at < 0:
    problems.append("NOTICE has no section for the Bolt server's crates")
else:
    for m in re.finditer(r"^  ([A-Za-z0-9_-]+) ([0-9][^ ]*) {2,}(\S.*)$", notice[at:], re.M):
        listed.add((m.group(1), m.group(2)))
for n, v in sorted(expected - listed):
    problems.append(f"NOTICE does not name {n} {v}, which the server links")
for n, v in sorted(listed - expected):
    problems.append(f"NOTICE names {n} {v}, which bolt/Cargo.lock does not lock for Linux")

for p in problems:
    print("FAIL:", p)
if problems:
    sys.exit(1)
print(f"bolt deps: {len(approved)} approved, {len(packages) - 1} locked crates, all in their trees; "
      f"NOTICE names the {len(expected)} linked on Linux")
PY
