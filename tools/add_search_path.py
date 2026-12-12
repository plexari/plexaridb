#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
add_search_path.py — Add `SET search_path = plexaridb, pg_catalog, pg_temp` to every
CREATE FUNCTION that doesn't already have it.

Guards against CWE-426 (untrusted search path) by setting an explicit,
minimal search_path on each function, so a function or operator created in
a schema an attacker controls can't shadow one the body calls.

Algorithm:
  1. Tokenize the SQL into top-level statements (handle `$$...$$` and
     `$tag$...$tag$` dollar-quoting).
  2. For each statement that is a CREATE [OR REPLACE] FUNCTION (its first
     token after comments; a DO block or a comment that names one is not):
     a. Skip if `SET search_path` appears anywhere in it
        (case-insensitive), the body included.
     b. Find the insertion point: the first standalone `AS` (in capitals) outside
        comments and single-quoted strings.
     c. Insert `SET search_path = plexaridb, pg_catalog, pg_temp` on its
        own line, just before that `AS`.
  3. Write the modified file in place.

Idempotent: running again is a no-op, since a statement that already
contains `SET search_path` is skipped.

Usage:
    python3 tools/add_search_path.py sql/extension/007_apoc.sql
    python3 tools/add_search_path.py --check sql/extension/007_apoc.sql
    python3 tools/add_search_path.py --dry-run sql/extension/007_apoc.sql
"""

from __future__ import annotations

import argparse
import re
import sys


# Finds CREATE [OR REPLACE] FUNCTION anywhere in a statement's text.
FUNC_HEADER_RE = re.compile(
    r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\b",
    re.IGNORECASE | re.MULTILINE,
)


def split_statements(sql: str) -> list[tuple[int, int]]:
    """Return list of (start, end) character offsets of each top-level SQL
    statement, splitting on `;` outside dollar-quoted strings, single-quoted
    strings and comments.  A statement's span starts right after the
    previous `;`, so it includes the comments before the statement.

    Dollar quotes can be `$$` or `$tag$`.
    """
    spans: list[tuple[int, int]] = []
    i = 0
    n = len(sql)
    stmt_start = 0
    # Stack of open dollar-quote tags (empty = not inside one)
    dollar_stack: list[str] = []
    while i < n:
        c = sql[i]
        if dollar_stack:
            # Inside dollar-quoted block — look for matching close
            tag = dollar_stack[-1]
            if c == "$":
                # Check if this is the matching close: $tag$
                close = "$" + tag + "$"
                if sql.startswith(close, i):
                    dollar_stack.pop()
                    i += len(close)
                    continue
            i += 1
            continue
        if c == "-" and i + 1 < n and sql[i + 1] == "-":
            # Line comment
            j = sql.find("\n", i)
            i = j + 1 if j != -1 else n
            continue
        if c == "/" and i + 1 < n and sql[i + 1] == "*":
            # Block comment
            j = sql.find("*/", i + 2)
            i = j + 2 if j != -1 else n
            continue
        if c == "'":
            # Single-quoted string — find end (handles doubled '')
            j = i + 1
            while j < n:
                if sql[j] == "'":
                    if j + 1 < n and sql[j + 1] == "'":
                        j += 2
                        continue
                    j += 1
                    break
                j += 1
            i = j
            continue
        if c == "$":
            # Start of a dollar quote?  $$ or $tag$
            m = re.match(r"\$([A-Za-z_]\w*)?\$", sql[i:])
            if m:
                tag = m.group(1) or ""
                dollar_stack.append(tag)
                i += m.end()
                continue
            i += 1
            continue
        if c == ";":
            spans.append((stmt_start, i + 1))
            stmt_start = i + 1
            i += 1
            continue
        i += 1
    if stmt_start < n and sql[stmt_start:].strip():
        spans.append((stmt_start, n))
    return spans


def _skip_leading_comments(stmt: str) -> str:
    """stmt from its first token: leading whitespace, -- line comments and
    /* block comments */ removed."""
    i, n = 0, len(stmt)
    while i < n:
        if stmt[i].isspace():
            i += 1
        elif stmt.startswith("--", i):
            j = stmt.find("\n", i)
            i = n if j == -1 else j + 1
        elif stmt.startswith("/*", i):
            j = stmt.find("*/", i + 2)
            i = n if j == -1 else j + 2
        else:
            break
    return stmt[i:]


def transform_create_function(stmt: str) -> str | None:
    """Given a CREATE FUNCTION statement, return the transformed version
    with `SET search_path = plexaridb, pg_catalog, pg_temp` inserted, or None if
    no change is needed (already has it, or not a CREATE FUNCTION)."""
    # The statement itself must be the CREATE FUNCTION: the words in a
    # comment before another statement, or inside a DO block's body, are not.
    if not FUNC_HEADER_RE.match(_skip_leading_comments(stmt)):
        return None
    # Already has SET search_path?  (Anywhere in the statement, so a body
    # that runs SET search_path itself also counts.)
    if re.search(r"\bSET\s+search_path\b", stmt, re.IGNORECASE):
        return None
    # Find the insertion point.  The function declaration is roughly:
    #   CREATE [OR REPLACE] FUNCTION name(args) RETURNS type [options...]
    #     [LANGUAGE x] [STRICT|VOLATILE|...]
    #     [AS $$ body $$ | AS 'lib', 'sym' ]
    #     [LANGUAGE x];     -- (LANGUAGE can also appear after AS)
    #
    # The safest universal insertion point is "right before the body",
    # which is "right before AS" (whether AS $$, AS 'lib',
    # or for plpgsql AS $func$ ... $func$).
    #
    # But some functions are C-only with no body: `... LANGUAGE c
    # AS 'MODULE_PATHNAME', 'symbol';` — also have AS, just earlier.
    #
    # Strategy: find the first `AS`, in capitals with whitespace on both
    # sides, outside any comment or single-quoted string.  Comments and
    # strings are blanked first, because an `AS` inside a comment between
    # the header and the real `AS` would put the SET clause inside the
    # comment.  Dollar-quoted text is not blanked; the body comes after the
    # first `AS`, so it is never searched.

    def strip_comments_and_strings(text: str) -> str:
        """Replace -- line comments, /* block comments */, and single-
        quoted string literals with spaces of the same length.  Keeps
        byte offsets stable so the regex match position still maps to
        the original `stmt`."""
        out = list(text)
        i = 0
        n = len(text)
        while i < n:
            c = text[i]
            if c == "-" and i + 1 < n and text[i + 1] == "-":
                # line comment until newline
                j = text.find("\n", i)
                end = j if j != -1 else n
                for k in range(i, end):
                    out[k] = " "
                i = end
                continue
            if c == "/" and i + 1 < n and text[i + 1] == "*":
                j = text.find("*/", i + 2)
                end = (j + 2) if j != -1 else n
                for k in range(i, end):
                    out[k] = " "
                i = end
                continue
            if c == "'":
                # single-quoted string; handle doubled ''
                j = i + 1
                while j < n:
                    if text[j] == "'":
                        if j + 1 < n and text[j + 1] == "'":
                            j += 2
                            continue
                        j += 1
                        break
                    j += 1
                for k in range(i, min(j, n)):
                    out[k] = " "
                i = j
                continue
            i += 1
        return "".join(out)

    cleaned = strip_comments_and_strings(stmt)
    m = re.search(r"(?<=\s)AS(?=\s|$)", cleaned)
    if m is None:
        return None  # Malformed or unusual — leave alone

    # PG grammar:
    #   CREATE FUNCTION name(args) RETURNS type [options...] AS body
    # The SET clause is one of the "options" and must appear BETWEEN
    # `RETURNS type` and `AS`.  We insert it RIGHT BEFORE `AS`, on a
    # new line with the same indentation as the line containing AS.
    insertion_point = m.start()
    line_start = stmt.rfind("\n", 0, insertion_point) + 1
    indent = ""
    for ch in stmt[line_start:insertion_point]:
        if ch in (" ", "\t"):
            indent += ch
        else:
            break

    # Insert a new line that ends just before `AS`, with the same indent
    # as the AS line.  The insertion goes immediately before the AS token
    # (not before the line), which keeps any option keywords before it
    # (LANGUAGE, IMMUTABLE, STRICT, ...) on their line.
    insert = f"\n{indent}SET search_path = plexaridb, pg_catalog, pg_temp"
    # If `AS` is at start-of-line (line_start == insertion_point),
    # insert before line_start so we don't get a blank-line artifact.
    if line_start == insertion_point:
        # AS is at the start of its line — insert before that line
        insert = f"{indent}SET search_path = plexaridb, pg_catalog, pg_temp\n"
        return stmt[:line_start] + insert + stmt[line_start:]
    # AS is on a line with other tokens (e.g. "RETURNS TEXT AS $$") —
    # insert immediately before AS, with a newline separator
    return stmt[:insertion_point] + insert + "\n" + indent + stmt[insertion_point:]


def process(path: str, check_only: bool = False, dry_run: bool = False) -> int:
    """Process one file.  Returns the number of CREATE FUNCTION statements
    that were modified (or would be in --check mode)."""
    with open(path) as f:
        sql = f.read()

    spans = split_statements(sql)
    pieces: list[str] = []
    last = 0
    n_changed = 0
    for start, end in spans:
        stmt = sql[start:end]
        new = transform_create_function(stmt)
        # Emit anything between last and start (whitespace/comments)
        pieces.append(sql[last:start])
        if new is None:
            pieces.append(stmt)
        else:
            pieces.append(new)
            n_changed += 1
        last = end
    pieces.append(sql[last:])
    new_sql = "".join(pieces)

    if check_only:
        if n_changed:
            print(f"{path}: {n_changed} CREATE FUNCTION need SET search_path")
        return n_changed

    if new_sql == sql:
        return 0

    if dry_run:
        print(f"{path}: would modify {n_changed} CREATE FUNCTION")
        return n_changed

    with open(path, "w") as f:
        f.write(new_sql)
    print(f"{path}: added SET search_path to {n_changed} CREATE FUNCTION")
    return n_changed


def main() -> int:
    parser = argparse.ArgumentParser(description="Add SET search_path to CREATE FUNCTION")
    parser.add_argument("paths", nargs="+", help="SQL files to process")
    parser.add_argument("--check", action="store_true",
                        help="Report changes that would be made, exit 1 if any")
    parser.add_argument("--dry-run", action="store_true",
                        help="Report changes without writing files")
    args = parser.parse_args()

    total = 0
    for path in args.paths:
        total += process(path, check_only=args.check, dry_run=args.dry_run)

    if args.check:
        return 1 if total else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
