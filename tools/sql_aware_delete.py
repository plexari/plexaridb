#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
sql_aware_delete.py — Delete CREATE FUNCTION / CREATE TABLE / INSERT / COMMENT
statements from .sql files using a real SQL lexer.

Why this exists: bulk deletion with a line-anchored regex breaks on multi-line
strings.  A regex like `^COMMENT ON FUNCTION pdb_trim` matches lines inside
ANOTHER function's multi-line docstring (a `COMMENT ON FUNCTION foo IS '...
SELECT pdb_trim(...) ...'`), deletes only that line, and leaves the rest of
the string as orphan SQL that PostgreSQL rejects with a syntax error.

Algorithm:
  1. Walk the file as a token stream, tracking quote state through
     single-quotes (with `''` apostrophe escape), `$tag$...$tag$`
     dollar-quotes, `--` line comments, and `/* ... */` block comments.
     Only a `;` outside every quote and comment terminates a statement.
  2. For each top-level statement, strip leading whitespace + line comments
     + block comments (iteratively, fixed-point, until nothing changes —
     a single regex pass misses `-- a\n\n-- b\n CREATE …` patterns).
  3. Match the stripped statement prefix against:
       CREATE [OR REPLACE] FUNCTION name(  →  delete if name in --functions
       COMMENT ON FUNCTION name(            →  delete if name in --functions
       CREATE TABLE [IF NOT EXISTS] name    →  delete if name in --tables
       CREATE TABLE [IF NOT EXISTS] name    →  delete 2nd+ occurrences if name in --duplicate-tables
       INSERT INTO name                     →  delete if name in --tables (seed data)
       COMMENT ON TABLE name                →  delete if name in --tables
       CREATE INDEX ... ON name             →  delete if name in --tables
  4. Re-join the kept statements; a run of two or more blank lines
     becomes one.

Idempotent: running twice is a no-op (the second run finds 0 statements
matching the deletion list because they're gone).

Usage:
    # Delete a list of functions from a file:
    tools/sql_aware_delete.py --functions pdb_trim,pdb_ltrim \\
        sql/modules/utilities/values.sql

    # Take function names from a newline-separated file:
    tools/sql_aware_delete.py --functions-file /tmp/functions.txt \\
        sql/modules/utilities/values.sql

    # Delete functions + tables + their seed inserts:
    tools/sql_aware_delete.py --functions-file /tmp/functions.txt \\
        --tables pdb_tasks,pdb_optimizer_rules \\
        sql/modules/utilities/values.sql

    # Drop only the 2nd+ duplicate CREATE TABLE declaration (keep the first):
    tools/sql_aware_delete.py --duplicate-tables pdb_query_cache \\
        sql/modules/utilities/values.sql

    # Dry run — print what would be deleted, don't write:
    tools/sql_aware_delete.py --dry-run --functions pdb_trim \\
        sql/modules/utilities/values.sql

After deletion, regenerate any extension SQL bundle that includes the
modified file, then run the test suite.  Expect some test files to need
edits to drop their references to deleted functions; those edits are
separate from this tool.
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import Counter
from pathlib import Path


def strip_leading(s: str) -> str:
    """Strip leading whitespace + `--` line comments + `/* */` block
    comments iteratively, until nothing changes.  A single non-greedy
    regex pass doesn't handle `-- a\\n\\n-- b\\n` (blank line BETWEEN
    two comment groups) — the trailing `\\s*` matches the blank line and
    the regex returns without consuming the second comment.
    """
    prev = None
    while prev != s:
        prev = s
        s = re.sub(r"^\s+", "", s)
        s = re.sub(r"^--[^\n]*\n?", "", s)
        s = re.sub(r"^/\*.*?\*/", "", s, flags=re.DOTALL)
    return s


def find_statements(text: str):
    """Yield (start, end, statement_text) for every top-level SQL statement.

    Tracks quote state so a `;` inside a string literal doesn't terminate
    a statement.  Handles single-quotes with `''` apostrophe escape,
    `$tag$...$tag$` dollar-quotes (matching tag required to close),
    `--` line comments, and `/* */` block comments.

    The leading whitespace before the first statement is consumed; each
    yielded statement includes its leading inter-statement content
    (preceding comments and blank lines) so editors can preserve or
    delete it as a unit.
    """
    n = len(text)
    stmt_start = 0
    while stmt_start < n and text[stmt_start] in " \t\n":
        stmt_start += 1
    i = stmt_start
    while i < n:
        ch = text[i]
        # -- line comment
        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            j = text.find("\n", i)
            i = j + 1 if j >= 0 else n
            continue
        # /* */ block comment
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            i = j + 2 if j >= 0 else n
            continue
        # '...' single-quoted string with '' escape
        if ch == "'":
            i += 1
            while i < n:
                if text[i] == "'":
                    if i + 1 < n and text[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            continue
        # $tag$...$tag$ dollar-quoted string
        if ch == "$":
            j = text.find("$", i + 1)
            if j < 0:
                i += 1
                continue
            tag = text[i : j + 1]
            if not re.fullmatch(r"\$\w*\$", tag):
                i += 1
                continue
            close = text.find(tag, j + 1)
            i = close + len(tag) if close >= 0 else n
            continue
        # ; terminates a statement at top level
        if ch == ";":
            stmt_end = i + 1
            if stmt_end < n and text[stmt_end] == "\n":
                stmt_end += 1
            yield (stmt_start, stmt_end, text[stmt_start:stmt_end])
            stmt_start = stmt_end
            i = stmt_end
            continue
        i += 1
    # Trailing content with no terminating ;
    if stmt_start < n:
        yield (stmt_start, n, text[stmt_start:n])


def classify(stmt: str, functions: set, tables: set, duplicate_tables: set,
             seen_duplicates: set):
    """Return (kind, name) if this statement should be deleted, else None.

    `seen_duplicates` is mutated to track which duplicate-table names have
    been seen so far; the FIRST occurrence is kept, subsequent ones marked
    for deletion.
    """
    s = strip_leading(stmt)

    m = re.match(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([a-z0-9_]+)\s*\(",
                 s, re.IGNORECASE)
    if m and m.group(1) in functions:
        return ("function", m.group(1))

    m = re.match(r"COMMENT\s+ON\s+FUNCTION\s+([a-z0-9_]+)\s*\(",
                 s, re.IGNORECASE)
    if m and m.group(1) in functions:
        return ("comment-fn", m.group(1))

    m = re.match(r"CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?([a-z0-9_]+)",
                 s, re.IGNORECASE)
    if m:
        tbl = m.group(1)
        if tbl in tables:
            return ("table", tbl)
        if tbl in duplicate_tables:
            if tbl in seen_duplicates:
                return ("table-duplicate", tbl)
            seen_duplicates.add(tbl)

    m = re.match(r"INSERT\s+INTO\s+([a-z0-9_]+)", s, re.IGNORECASE)
    if m and m.group(1) in tables:
        return ("insert", m.group(1))

    m = re.match(r"COMMENT\s+ON\s+TABLE\s+([a-z0-9_]+)", s, re.IGNORECASE)
    if m and m.group(1) in tables:
        return ("comment-table", m.group(1))

    m = re.match(
        r"CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:IF\s+NOT\s+EXISTS\s+)?[a-z0-9_]+\s+ON\s+([a-z0-9_]+)",
        s, re.IGNORECASE)
    if m and m.group(1) in tables:
        return ("index", m.group(1))

    return None


def process(path: Path, functions: set, tables: set, duplicate_tables: set,
            dry_run: bool):
    text = path.read_text()
    kept = []
    deleted = []
    last_end = 0
    seen_duplicates = set()
    for start, end, stmt in find_statements(text):
        if start > last_end:
            kept.append(text[last_end:start])
        result = classify(stmt, functions, tables, duplicate_tables,
                          seen_duplicates)
        if result:
            deleted.append((result[0], result[1]))
        else:
            kept.append(stmt)
        last_end = end
    if last_end < len(text):
        kept.append(text[last_end:])

    new_text = "".join(kept)
    # A run of two or more blank lines becomes one; deletions leave such
    # runs behind.
    new_text = re.sub(r"\n\n\n+", "\n\n", new_text)

    if not deleted:
        print(f"{path}: 0 deletions")
        return 0

    by_kind = Counter(deleted)
    # The summary: the total, and a count for each kind.
    kind_totals = Counter(k for k, _ in deleted)
    summary_parts = [f"{kind}={count}" for kind, count in sorted(kind_totals.items())]
    print(f"{path}: {len(deleted)} deletions ({', '.join(summary_parts)})")
    for (kind, name), count in sorted(by_kind.items()):
        print(f"  {kind} {name}{f' (×{count})' if count > 1 else ''}")

    if not dry_run:
        path.write_text(new_text)
    else:
        print(f"  (dry-run — file not written)")

    return len(deleted)


def parse_csv_or_file(value: str | None, file_path: str | None) -> set:
    """Parse a comma-separated list OR a newline-separated file into a set."""
    result = set()
    if value:
        result.update(s.strip() for s in value.split(",") if s.strip())
    if file_path:
        with open(file_path) as f:
            result.update(line.strip() for line in f if line.strip())
    return result


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__.split("\n\n")[0],
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--functions",
                        help="Comma-separated function names to delete")
    parser.add_argument("--functions-file",
                        help="Newline-separated file of function names to delete")
    parser.add_argument("--tables",
                        help="Comma-separated table names to delete (also drops their INSERT/COMMENT/INDEX statements)")
    parser.add_argument("--tables-file",
                        help="Newline-separated file of table names to delete")
    parser.add_argument("--duplicate-tables",
                        help="Comma-separated tables where ONLY the 2nd+ `CREATE TABLE` declaration is deleted (keep the first)")
    parser.add_argument("--dry-run", action="store_true",
                        help="Print what would be deleted; don't modify files")
    parser.add_argument("paths", nargs="+",
                        help="SQL files to process")
    args = parser.parse_args()

    functions = parse_csv_or_file(args.functions, args.functions_file)
    tables = parse_csv_or_file(args.tables, args.tables_file)
    duplicate_tables = parse_csv_or_file(args.duplicate_tables, None)

    if not (functions or tables or duplicate_tables):
        parser.error("at least one of --functions, --functions-file, "
                     "--tables, --tables-file, or --duplicate-tables required")

    total = 0
    for raw in args.paths:
        path = Path(raw)
        if not path.exists():
            print(f"{path}: not found", file=sys.stderr)
            return 1
        total += process(path, functions, tables, duplicate_tables,
                         args.dry_run)

    print(f"\nTotal: {total} statements {'(dry-run)' if args.dry_run else 'deleted'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
