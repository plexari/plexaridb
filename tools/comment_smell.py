#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
comment_smell.py — flag comment smells per docs/COMMENT_STYLE.md.

Catches the part of the style guide a regex can decide.  Judgement calls
(session narrative, failed-attempt postmortems, hedges) are left to the
reviewer (agents/skills/comment-style.md); this tool covers only what a
regex can decide without false positives in normal source.

Smells detected (R4 and R5 are this tool's labels for two of the smells the
style guide lists; they appear in its output):

  R4  Untracked TODO/FIXME — a TODO or FIXME with no `(#NNN)` tracking link
      and no actionable precondition.  HACK / XXX markers are never allowed.
  R5  .internal/ scope-doc reference — those paths are not in the public repo.

These are the rules a regex can decide with almost no false positives on
the src/ tree.  The remaining smells in the style guide need judgement and
are deliberately not linted here, to keep the signal clean:

  R3 (benchmark numbers) is deliberately left out.  A regex can't separate a
     stale run result ("465ms -> 132ms on the large dataset" — a real smell) from an
     algorithmic cost model ("~1us per edge", a coefficient) or a TCK
     duration example ("400ms normalizes to ...", domain math).  On the real
     tree most of its hits are false positives.  Leave R3 (plus
     session-narrative, bug-archaeology, postmortems, hedges) to the
     reviewer (agents/skills/comment-style.md), who applies judgement.

Only text *inside comments* is scanned.  The extractor skips string and
char literals, so a `'TODO'` in a SQL string never trips the linter; only
real `/* */`, `//`, `--` and (in scripts) `#` comments do.  Python
docstrings are not scanned.

Scope: C, SQL and script files (.sh, .py, .pl) under the paths given,
src/, sql/ and tools/ by default.  Generated files (sql/extension/versions/)
are skipped.

Usage:
    comment_smell.py [--quiet] [--staged] [PATHS...]

    PATHS     files or directories to scan (default: src/ sql/ tools/)
    --staged  scan only git-staged files (for a pre-commit hook)
    --quiet   on a clean run, print nothing (findings and the FAIL line still print)

Exit code: 0 if clean, 1 if any smell found (so it can gate a hook / CI).
"""

import argparse
import os
import re
import subprocess
import sys

# Files we never scan: auto-generated, vendored, or out of comment-style scope.
# This linter itself is exempt — its rule descriptions necessarily quote the
# very tokens it flags (TODO, HACK, .internal/), so scanning it self-trips.
SKIP_PATH_SUBSTR = (
    "/sql/extension/versions/",  # concatenated by build_extension_sql.sh
    "/.git/",
    "comment_smell.py",          # self: documents the patterns it detects
)

C_EXT = {".c", ".h"}
SQL_EXT = {".sql"}
SCRIPT_EXT = {".sh", ".py", ".pl"}
SCANNABLE_EXT = C_EXT | SQL_EXT | SCRIPT_EXT

# ----- smell patterns (applied to extracted comment text only) -----

# R4: TODO/FIXME that lack a tracking link `(#123)` and an actionable
# precondition.  A TODO passes if it has `(#<digits>)` or a "when", "once",
# "until" or "after" clause naming a precondition.  HACK and XXX always fail.
RE_TODO = re.compile(r"\b(TODO|FIXME)\b", re.IGNORECASE)
RE_TODO_OK = re.compile(
    r"\(#\d+\)"                       # (#123) tracking link
    r"|\b(when|once|until|after)\b",  # actionable precondition clause
    re.IGNORECASE,
)
RE_HACK_XXX = re.compile(r"\b(HACK|XXX)\b")

# R5: reference to an .internal/ scope doc.
RE_INTERNAL = re.compile(r"\.internal/")

SMELLS = (
    # (label, rule, predicate)  — predicate(comment_text) -> matched substring or None
    ("untracked TODO/FIXME", "R4",
     lambda t: _todo_finding(t)),
    ("HACK/XXX marker", "R4",
     lambda t: _first(RE_HACK_XXX, t)),
    (".internal/ scope-doc reference", "R5",
     lambda t: _first(RE_INTERNAL, t)),
)


def _first(rx, text):
    m = rx.search(text)
    return m.group(0) if m else None


def _todo_finding(text):
    """A TODO/FIXME is a finding only if it has no tracking link/precondition."""
    if RE_TODO.search(text) and not RE_TODO_OK.search(text):
        return _first(RE_TODO, text)
    return None


# ----- comment extraction (string-literal aware) -----

def _extract_comments_c(src):
    """Yield (line_no, comment_text) for // and /* */ comments in C/SQL-block
    source.  Skips comment markers that appear inside "..." or '...' literals."""
    return _extract(src, line_comment="//", block=("/*", "*/"))


def _extract_comments_sql(src):
    return _extract(src, line_comment="--", block=("/*", "*/"))


def _extract_comments_hash(src):
    # Shell/Python/Perl: # line comments, no block comments.  A leading-line
    # shebang and SPDX header are comments too, but they never carry smells.
    return _extract(src, line_comment="#", block=None)


def _extract(src, line_comment, block):
    """Tiny state machine: walk chars, track whether inside a string/char
    literal, emit comment bodies.  Good enough for smell-grepping — it does
    not need to be a full lexer, only to avoid matching markers inside
    string literals."""
    out = []
    i, n = 0, len(src)
    line = 1
    lc = line_comment
    b_open, b_close = (block if block else (None, None))
    while i < n:
        ch = src[i]
        if ch == "\n":
            line += 1
            i += 1
            continue
        # String / char literal — skip to its close, honoring backslash escapes.
        if ch in ('"', "'"):
            quote = ch
            i += 1
            while i < n and src[i] != quote:
                if src[i] == "\\":
                    i += 1
                if i < n and src[i] == "\n":
                    line += 1
                i += 1
            i += 1
            continue
        # Block comment.
        if b_open and src.startswith(b_open, i):
            start_line = line
            i += len(b_open)
            buf = []
            while i < n and not src.startswith(b_close, i):
                if src[i] == "\n":
                    line += 1
                buf.append(src[i])
                i += 1
            i += len(b_close)
            out.append((start_line, "".join(buf)))
            continue
        # Line comment.
        if src.startswith(lc, i):
            start_line = line
            i += len(lc)
            buf = []
            while i < n and src[i] != "\n":
                buf.append(src[i])
                i += 1
            out.append((start_line, "".join(buf)))
            continue
        i += 1
    return out


def extract_comments(path):
    ext = os.path.splitext(path)[1]
    with open(path, "r", errors="replace") as fh:
        src = fh.read()
    if ext in C_EXT:
        return _extract_comments_c(src)
    if ext in SQL_EXT:
        return _extract_comments_sql(src)
    if ext in SCRIPT_EXT:
        return _extract_comments_hash(src)
    return []


# ----- driver -----

def should_skip(path):
    norm = "/" + path.replace(os.sep, "/").lstrip("/")
    return any(s in norm for s in SKIP_PATH_SUBSTR)


def scan_file(path):
    """Return a list of (line_no, label, rule, snippet) findings."""
    findings = []
    for line_no, text in extract_comments(path):
        for label, rule, pred in SMELLS:
            hit = pred(text)
            if hit:
                findings.append((line_no, label, rule, hit))
    return findings


def collect_paths(paths):
    files = []
    for p in paths:
        if os.path.isdir(p):
            for root, _dirs, names in os.walk(p):
                for name in names:
                    fp = os.path.join(root, name)
                    if os.path.splitext(name)[1] in SCANNABLE_EXT and not should_skip(fp):
                        files.append(fp)
        elif os.path.splitext(p)[1] in SCANNABLE_EXT and not should_skip(p):
            files.append(p)
    return sorted(set(files))


def staged_paths():
    out = subprocess.run(
        ["git", "diff", "--cached", "--name-only", "--diff-filter=ACM"],
        capture_output=True, text=True,
    )
    return [p for p in out.stdout.splitlines()
            if os.path.splitext(p)[1] in SCANNABLE_EXT
            and not should_skip(p) and os.path.exists(p)]


def main():
    ap = argparse.ArgumentParser(description="Flag comment smells (docs/COMMENT_STYLE.md).")
    ap.add_argument("paths", nargs="*", help="files or dirs (default: src/ sql/ tools/)")
    ap.add_argument("--staged", action="store_true", help="scan git-staged files only")
    ap.add_argument("--quiet", action="store_true", help="findings + summary only")
    args = ap.parse_args()

    if args.staged:
        files = staged_paths()
    elif args.paths:
        files = collect_paths(args.paths)
    else:
        files = collect_paths([d for d in ("src", "sql", "tools") if os.path.isdir(d)])

    total = 0
    flagged_files = 0
    for path in files:
        findings = scan_file(path)
        if not findings:
            continue
        flagged_files += 1
        total += len(findings)
        for line_no, label, rule, snippet in findings:
            print(f"{path}:{line_no}: [{rule}] {label}: '{snippet.strip()}'")

    if total == 0:
        if not args.quiet:
            print(f"PASS: no comment smells in {len(files)} file(s)")
        return 0

    print(f"\nFAIL: {total} comment smell(s) in {flagged_files} file(s). "
          f"See docs/COMMENT_STYLE.md.")
    return 1


if __name__ == "__main__":
    sys.exit(main())
