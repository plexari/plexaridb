#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-scan-roots.sh -- every repository path a rule script, a Makefile
# or a Compose bind mount names is in the tree.
#
# THE CLASS
#
# A rule that scans a directory the tree no longer has reads nothing and
# passes.  grep -r, find and glob over a missing directory are silent (most
# rules send grep's complaint to /dev/null), so the rule reports OK while it
# checks no file.  After the C Bolt server moved to Rust, four rules and
# `make audit` went on scanning its old directory and an older layout's
# directories, and nothing noticed.
#
# THE RULE
#
# In scripts/check-*.sh, scripts/ci/*.sh and every tracked Makefile, outside
# whole-line comments, a word that starts with one of the tree's tracked
# top-level directories and a slash (src/..., sql/..., test/..., bolt/...)
# is a repository path.  Its root -- the path up to the first glob or
# variable character (* ? [ { % $), without a trailing slash -- must be a
# tracked file or a directory holding one (`git ls-files`).  A root cut by
# a glob, or ending in _ or - (a file-name prefix), must begin some tracked
# path.  A tree without a top-level directory (the public copy has no
# enterprise/) has no paths under it to check.
#
# In every tracked Compose file (docker-compose*.yml, compose*.yml), a
# list item or source: written as a relative path -- the host side of a
# bind mount (./bench:/bench), an env_file -- must be a tracked file or a
# directory holding one, read from the file's directory (from the
# repository root for a snippet in ROOT_RELATIVE, which is pasted into a
# compose file there): Docker creates a missing mount source as an empty
# directory and mounts it, so the service starts over nothing.
#
# EXEMPT below holds the words that name something other than a file of
# the tree, each with its reason: build and test output, a path relative
# to another directory, a phrase that looks like a path.  An exemption
# that matches nothing fails, so the list does not outlive its reason.
# scripts/check-rule-teeth.sh is not read: its mutations plant missing
# paths on purpose.  Nor is this script: its exemptions name them.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import re, subprocess, sys

tracked = [f for f in subprocess.run(["git", "ls-files"], capture_output=True, text=True,
                                     check=True).stdout.split("\n") if f]
files = set(tracked)
dirs = set()
for f in tracked:
    parts = f.split("/")
    for i in range(1, len(parts)):
        dirs.add("/".join(parts[:i]))
tops = sorted({f.split("/")[0] for f in tracked if "/" in f})

# (file, word, reason)
EXEMPT = [
    ("scripts/check-definer-functions.sh", "test/sql/plexaridb_enterprise_definers.sql",
     "the enterprise extension's test, read only where enterprise/ is"),
    ("scripts/check-doc-counts.sh", "test/enterprise-only.txt",
     "the list of the enterprise extension's tests, read only where it is"),
    ("scripts/check-doc-claims.sh", "sql/pgq",
     "a phrase of a retired claim (Postgres's SQL/PGQ), not a path"),
    ("scripts/check-doc-claims.sh", r"docs/UPSTREAM-PLEXARIDB\.md",
     "an untracked notes file the scan of untracked Markdown exempts by name"),
    ("scripts/check-public-tree.sh", "docs/assets/",
     "what the public copy may hold under docs/, not a scan"),
    ("scripts/check-public-tree.sh", "docs/tsconfig.json",
     "what the public copy may hold under docs/, not a scan"),
    ("scripts/check-public-tree.sh", "docs/Dockerfile",
     "what the public copy may hold under docs/, not a scan"),
    ("scripts/ci/tck-diff.sh", "bench/.venv-embed/bin/python",
     "the bench host's own Python environment (ignored by git), used only where it exists"),
    ("scripts/ci/docs.sh", "scripts/generate-reference.mjs", "relative to docs/, where it runs"),
    ("scripts/ci/docs.sh", "scripts/generate-stats.mjs", "relative to docs/, where it runs"),
    ("scripts/ci/docs.sh", "scripts/generate-bench-tables.mjs", "relative to docs/, where it runs"),
    ("scripts/ci/docs.sh", "scripts/changelog.test.mjs", "relative to docs/, where it runs"),
    ("scripts/ci/docs.sh", "scripts/check-site.mjs", "relative to docs/, where it runs"),
    ("scripts/ci/compile-matrix.sh", "enterprise/plexaridb_enterprise.so", "build output"),
    ("scripts/ci/isolation.sh", "test/isolation/output_iso/regression.diffs", "test output"),
    ("scripts/ci/lib.sh", "test/isolation/output_iso", "test output"),
    ("Makefile", "bolt/target/release/plexaridb-bolt", "cargo's build output"),
    ("Makefile", "tck/results.json", "the report test-tck writes"),
]
ROOT_RELATIVE = {
    "enterprise/tools/siem_worker/deploy/docker-compose.snippet.yaml":
        "a service block to paste into the compose file at the repository root",
}
SKIP_FILES = {"scripts/check-rule-teeth.sh", "scripts/check-scan-roots.sh"}

targets = sorted(f for f in tracked
                 if (re.fullmatch(r"scripts/check-[^/]*\.sh", f)
                     or re.fullmatch(r"scripts/ci/[^/]*\.sh", f)
                     or f == "Makefile" or f.endswith("/Makefile"))
                 and f not in SKIP_FILES)
WORD = re.compile(r"(?<![\w./$\\-])((?:" + "|".join(re.escape(t) for t in tops) +
                  r")/[\w.*?{}/%$\\-]*)")
GLOB = re.compile(r"[*?\[{%$\\]")

def missing(word):
    word = word.replace("\\.", ".")
    cut = GLOB.search(word)
    root = (word[:cut.start()] if cut else word).rstrip(".")
    if not cut:
        root = root.rstrip("/")
    if "/" not in root.rstrip("/"):
        return False                      # a top-level directory and a glob
    if cut or root.endswith(("_", "-", "/")):
        return not any(f.startswith(root) for f in tracked)
    return root not in files and root not in dirs

exempt = {(f, w): r for f, w, r in EXEMPT}
used = set()
bad = []
for path in targets:
    for n, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if line.lstrip().startswith("#"):
            continue
        for m in WORD.finditer(line):
            word = m.group(1)
            if (path, word) in exempt:
                used.add((path, word))
                continue
            if missing(word):
                bad.append(f"  {path}:{n}: {word} is not in the tree")
for f, w, r in EXEMPT:
    if (f, w) in used:
        continue
    # A file or a top-level directory the tree does not carry (the public
    # copy has no enterprise/) leaves its exemptions nothing to match.
    if f not in files or w.split("/")[0] not in tops:
        continue
    bad.append(f"  EXEMPT: {f} no longer names {w}: take the entry out")
COMPOSE = re.compile(r"^\s*(?:-\s*|source:\s*)[\"']?(\.{1,2}(?:/[^:\"'\s]*)?)(?=[:\"'\s]|$)")
compose_files = [f for f in tracked
                 if re.fullmatch(r"(?:docker-)?compose[\w.-]*\.ya?ml", f.split("/")[-1])]
for path in compose_files:
    base = "" if path in ROOT_RELATIVE else (path.rsplit("/", 1)[0] if "/" in path else "")
    for n, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if line.lstrip().startswith("#"):
            continue
        m = COMPOSE.match(line)
        if not m:
            continue
        parts = []
        for p in ([base] if base else []) + m.group(1).split("/"):
            if p in ("", "."):
                continue
            if p == "..":
                parts = parts[:-1]
            else:
                parts.append(p)
        src = "/".join(parts)
        if src and src not in files and src not in dirs:
            bad.append(f"  {path}:{n}: the source {m.group(1)} is not in the tree")
for f in ROOT_RELATIVE:
    if f in files and f.split("/")[0] in tops and f not in compose_files:
        bad.append(f"  ROOT_RELATIVE: {f} is not a Compose file of the tree: take the entry out")
if bad:
    print("check-scan-roots: a rule or build target names a path the tree does not have "
          "(it scans nothing there); point it at the real path or remove it:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-scan-roots: OK ({len(targets)} files and {len(compose_files)} Compose files; "
      "every path they name is in the tree)")
PY
