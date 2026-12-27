#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-public-tree.sh -- the repository carries nothing its reader cannot
# use or should not see.
#
# THE CLASS
#
# This repository is the one that is published, as it stands, and
# development goes on beside records that are not published: work orders,
# internal notes, an earlier history.  A secret scan reads the tree for
# keys.  This check reads it for the rest of what a reader cannot
# follow: comments that send the reader to a private
# document, messages that cite internal decision ids, links to commits in
# a history this repository does not have, Markdown links to paths it does
# not carry, and docs that name source files the tree does not have.  Each
# one is a dead end for the reader, and some name what stays private.
#
# THE RULE
#
# Every line of every tracked file (or, given a directory, of that tree's
# tracked files) is read for:
#   personal-path  a path under a person's home directory (/home/<name>/,
#                  /Users/<name>/); a container's own user is listed below
#   private-doc    a file named under .internal/ or .claude/ (a bare mention
#                  of the directory is prose)
#   tracking-id    a work-order, insight, decision, requirement or
#                  acceptance id; the benchmark records under
#                  bench/comparisons/ are kept as they were taken
#   commit-link    a relative link to a commit (../../commit/<sha>): this
#                  history starts at one fresh commit
#   stale-source   a src/ file the tree does not have, named as a path (in
#                  Markdown: in backticks or a link, outside fenced code)
# and every Markdown file, outside fenced code, for:
#   broken-link    a relative link whose target the tree does not carry; and,
#                  outside the site's pages, a link from the root ("/...")
#                  that names no path of the tree: GitHub reads it from the
#                  repository's root, and only the site's build reads it
#                  from the site's
# and every benchmark run directory (bench/comparisons/results/<run>/) for:
#   run-evidence   a run's log (*.log), which the tree leaves out, or a run
#                  with neither a summary (comparison.md, accuracy.md) nor a
#                  per-run JSON, the evidence a doc's figure is checked by
# and every file under docs/ for:
#   docs-layout    a file outside the site (docs/src/, docs/public/, its
#                  build files and docs/scripts/) and the contributor docs
#                  (docs/README.md, COMMENT_STYLE.md,
#                  security/, assets/)
# scripts/check-public-tree.allow exempts one rule for one file, with its
# reason.
#
# usage: scripts/check-public-tree.sh [<tree-dir>]
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tree="${1:-}"
cd "$root"
[ -n "$tree" ] && tree="$(cd "$tree" && pwd)"
if [ -n "$tree" ] && [ "$tree" != "$root" ]; then
    files_cmd=(git -C "$tree" ls-files)
else
    tree="$root"
    files_cmd=(git ls-files)
fi

list="$(mktemp)"
trap 'rm -f "$list"' EXIT
"${files_cmd[@]}" > "$list"
python3 - "$tree" scripts/check-public-tree.allow "$list" <<'PY'
import os, re, sys

tree, allow_path, list_path = sys.argv[1], sys.argv[2], sys.argv[3]
files = [f for f in open(list_path, encoding="utf-8").read().split("\n") if f]
shipped = set(files)
dirs = {os.path.dirname(f) for f in files}
while any(d and os.path.dirname(d) not in dirs for d in dirs):
    dirs |= {os.path.dirname(d) for d in dirs}

def ships(rel):
    rel = rel.rstrip("/")
    return rel in shipped or rel in dirs or rel == ""

allow = set()
for raw in open(allow_path, encoding="utf-8"):
    line = raw.split("#", 1)[0].split()
    if len(line) >= 2:
        allow.add((line[0], line[1]))

CONTAINER_USERS = {"tigergraph", "postgres", "neo4j"}
PERSONAL = re.compile(r"/(?:home|Users)/([A-Za-z][A-Za-z0-9._-]*)/")
PRIVATE_DOC = re.compile(r"(?<![A-Za-z0-9_])\.(?:internal|claude)/[A-Za-z0-9_]")
TRACKING = re.compile(r"\b(?:WO-[0-9]+|INS-[0-9]{3}|ADR-[0-9]{3}|REQ-[A-Z]+-[0-9]{3}|AC-[A-Z]+-[0-9]{3})\b")
INLINE_CODE = re.compile(r"`[^`]*`")
# Read by the site's build, which puts its base path before a "/..." link.
SITE_PAGES = ("docs/src/content/", "docs/scripts/reference-notes/")
COMMIT = re.compile(r"\]\((?:\.\./)*commit/[0-9a-f]{7,40}\)")
FENCE = re.compile(r"^\s*(```|~~~)")
LINK = re.compile(r"(?<!\!)\[[^\]^][^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)|^\[[^\]^][^\]]*\]:\s*(\S+)")
SOURCE = re.compile(r"(?:`|\]\()(?:\.\./|\./)*(src/[A-Za-z0-9_/.-]+\.[ch])\b")
SOURCE_ANY = re.compile(r"(?:^|[\s\"'`(=:])(?:\$\{?[A-Za-z_]+\}?/)?(?:\.\./|\./)*(src/[A-Za-z0-9_/.-]+\.[ch])\b")
RECORDS = "bench/comparisons/"

findings = []
def report(rule, rel, n, text):
    if (rule, rel) not in allow:
        findings.append(f"{rel}:{n}: [{rule}] {text.strip()[:160]}")

for rel in files:
    path = os.path.join(tree, rel)
    if os.path.islink(path) or not os.path.isfile(path):
        continue
    try:
        text = open(path, encoding="utf-8").read()
    except (UnicodeDecodeError, OSError):
        continue
    markdown = rel.endswith((".md", ".mdx"))
    fenced = False
    for n, line in enumerate(text.split("\n"), 1):
        for m in PERSONAL.finditer(line):
            if m.group(1) not in CONTAINER_USERS:
                report("personal-path", rel, n, line)
                break
        if PRIVATE_DOC.search(line):
            report("private-doc", rel, n, line)
        if TRACKING.search(line) and not rel.startswith(RECORDS):
            report("tracking-id", rel, n, line)
        if COMMIT.search(line):
            report("commit-link", rel, n, line)
        if not markdown:
            for m in SOURCE_ANY.finditer(line):
                name = m.group(1)
                near = os.path.normpath(os.path.join(os.path.dirname(rel), name))
                if not ships(name) and not ships(near):
                    report("stale-source", rel, n, f"{name}  ({line.strip()})")
            continue
        if FENCE.match(line):
            fenced = not fenced
            continue
        if fenced:
            continue
        if not rel.startswith(SITE_PAGES):
            for m in LINK.finditer(INLINE_CODE.sub("code", line)):
                target = (m.group(1) or m.group(2)).split("#")[0].split("?")[0]
                if target.startswith("/") and not target.startswith("//") and not ships(target.strip("/")):
                    report("broken-link", rel, n, f"{target}  ({line.strip()})")
        for m in LINK.finditer(line):
            target = (m.group(1) or m.group(2)).split("#")[0].split("?")[0]
            if not target or target.startswith(("/", "<")) or re.match(r"^[a-z][a-z0-9+.-]*:", target):
                continue
            if COMMIT.search(f"]({target})"):
                continue
            resolved = os.path.normpath(os.path.join(os.path.dirname(rel), target))
            if resolved.startswith("..") or not ships(resolved):
                report("broken-link", rel, n, f"{target}  ({line.strip()})")
        for m in SOURCE.finditer(line):
            name = m.group(1)
            near = os.path.normpath(os.path.join(os.path.dirname(rel), name))
            if not ships(name) and not ships(near):
                report("stale-source", rel, n, f"{name}  ({line.strip()})")

# A benchmark run ships its evidence and not its console output.
RUNS = "bench/comparisons/results/"
runs = {}
for rel in files:
    if rel.startswith(RUNS) and rel.count("/") == 4:
        runs.setdefault(os.path.dirname(rel), []).append(os.path.basename(rel))
for d, names in sorted(runs.items()):
    for name in sorted(names):
        if name.endswith(".log"):
            report("run-evidence", f"{d}/{name}", 1, "a run's log is tracked; the tree carries a run's summary and per-run JSON, not its console output")
    if not any(n in ("comparison.md", "accuracy.md") or re.match(r".+_run[0-9]+\.json$", n)
               for n in names):
        report("run-evidence", d, 1, "a run is tracked without its summary or per-run JSON")

# docs/ ships the site and the contributor docs, nothing loose beside them.
DOCS_SHIP = ("docs/src/", "docs/public/", "docs/scripts/", "docs/security/", "docs/assets/")
DOCS_FILES = {"docs/README.md", "docs/COMMENT_STYLE.md",
              "docs/package.json", "docs/package-lock.json", "docs/astro.config.mjs",
              "docs/tsconfig.json", "docs/Dockerfile"}
for rel in files:
    if rel.startswith("docs/") and rel not in DOCS_FILES and not rel.startswith(DOCS_SHIP):
        report("docs-layout", rel, 1, "docs/ ships the site (docs/src/) and the contributor docs; "
               "move this into the site or the contributor docs, or leave it out")

for f in findings:
    print(f)
if findings:
    print(f"check-public-tree: {len(findings)} finding(s) in the tracked tree; "
          "fix the text, or exempt one rule for one file in scripts/check-public-tree.allow with its reason")
    sys.exit(1)
print(f"check-public-tree: OK ({len(files)} tracked files)")
PY
