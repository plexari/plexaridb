#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
check_sql_duplicates.py — find duplicate function/table definitions in .sql files.

PostgreSQL identifies a function by its name and **parameter types**, not
its parameter names.  So a same-file pair like

    CREATE OR REPLACE FUNCTION pdb_audit_query(
        p_table TEXT, p_operation TEXT, p_user TEXT,
        p_since TIMESTAMPTZ, p_limit INTEGER) ...

    CREATE OR REPLACE FUNCTION pdb_audit_query(
        p_table_name TEXT, p_row_id TEXT, p_operation TEXT,
        p_since TIMESTAMPTZ, p_limit INTEGER) ...

is one function from PostgreSQL's point of view: when the file loads, the
second definition replaces the first, or, when the parameter names differ
as they do here, fails with "cannot change name of input parameter".  A
test that asserts only `count(*) >= 0` won't notice the first definition
is gone.

This linter splits each .sql file into top-level statements (with the
same SQL-aware lexer as tools/sql_aware_delete.py, which handles quotes,
dollar-quotes, line comments and block comments), then for each
`CREATE [OR REPLACE] FUNCTION name(...)` extracts the parameter TYPE
sequence (ignoring names and DEFAULT clauses).  If two definitions in
the same file share the same (name, type sequence), that's a
collision.

Also checks for duplicate `CREATE TABLE [IF NOT EXISTS] name` in the
same file, the same kind of mistake.

**Cross-file mode** (`--cross-file`, opt-in): after the per-file pass,
the linter collects all function/table definitions across the files
passed in one invocation and reports any (name, signature) that
appears in more than one file, such as one function defined in three
files.

It is off by default because many cross-file duplicates are deliberate:
the install script `CREATE EXTENSION plexaridb` runs holds the
`sql/extension/*.sql` files and then the default `sql/modules/` files,
which define some of the same tables again with `CREATE TABLE IF NOT
EXISTS`.
Turned on by default, those would drown the real findings.  Use
--cross-file when hunting duplicates.

Exits 0 if no collisions; exits 1 with a report otherwise.

Usage:
    python3 tools/check_sql_duplicates.py sql/modules/utilities/*.sql
    python3 tools/check_sql_duplicates.py --quiet sql/modules/utilities/values.sql
    python3 tools/check_sql_duplicates.py --cross-file sql/extension/*.sql sql/modules/*/*.sql

scripts/ci/lint.sh runs this, with --quiet, over the SQL files it
lints.
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import defaultdict
from pathlib import Path


# --- SQL-aware lexer (mirrors tools/sql_aware_delete.py) -----------------

def find_statements(text: str):
    """Yield (start_offset, statement_text) for every top-level SQL statement.

    Tracks: '...' single-quotes (with '' escape), $tag$...$tag$ dollar-quotes,
    -- line comments, /* */ block comments.  Only a `;` outside every quote
    and comment terminates a statement.
    """
    n = len(text)
    stmt_start = 0
    while stmt_start < n and text[stmt_start] in " \t\n":
        stmt_start += 1
    i = stmt_start
    while i < n:
        ch = text[i]
        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            j = text.find("\n", i)
            i = j + 1 if j >= 0 else n
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            i = j + 2 if j >= 0 else n
            continue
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
        if ch == ";":
            stmt_end = i + 1
            if stmt_end < n and text[stmt_end] == "\n":
                stmt_end += 1
            yield (stmt_start, text[stmt_start:stmt_end])
            stmt_start = stmt_end
            i = stmt_end
            continue
        i += 1
    if stmt_start < n:
        yield (stmt_start, text[stmt_start:n])


def strip_leading(s: str) -> str:
    """Iteratively strip leading whitespace + line + block comments."""
    prev = None
    while prev != s:
        prev = s
        s = re.sub(r"^\s+", "", s)
        s = re.sub(r"^--[^\n]*\n?", "", s)
        s = re.sub(r"^/\*.*?\*/", "", s, flags=re.DOTALL)
    return s


# --- Parameter parser ----------------------------------------------------

def parse_function_signature(stmt: str):
    """Given a CREATE [OR REPLACE] FUNCTION statement, return (name, type_sig)
    where type_sig is a tuple of normalised type names extracted from the
    parameter list.  Returns None if the statement isn't a function def.

    PostgreSQL identifies a function by its parameter types (not names,
    not DEFAULT clauses), so this is the key that tells two functions apart.
    OUT parameters are ignored (they don't participate in overload
    resolution).  INOUT and IN parameters are included.
    """
    s = strip_leading(stmt)
    m = re.match(
        r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([a-z0-9_.]+)\s*\(",
        s, re.IGNORECASE,
    )
    if not m:
        return None
    name = m.group(1).lower()
    # Locate the matching ) — track parentheses depth, respect quotes
    paren_start = m.end() - 1  # position of the opening (
    i = paren_start + 1
    depth = 1
    n = len(s)
    while i < n and depth > 0:
        ch = s[i]
        if ch == "'":
            i += 1
            while i < n:
                if s[i] == "'":
                    if i + 1 < n and s[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            continue
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                break
        i += 1
    if depth != 0:
        return None  # malformed; skip
    params_text = s[paren_start + 1 : i].strip()
    if not params_text:
        return (name, ())
    # Split params on top-level commas (respect nested parens for numeric(10,2))
    params = []
    cur = []
    depth = 0
    in_str = False
    for ch in params_text:
        if in_str:
            cur.append(ch)
            if ch == "'":
                in_str = False
            continue
        if ch == "'":
            in_str = True
            cur.append(ch)
            continue
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            params.append("".join(cur).strip())
            cur = []
            continue
        cur.append(ch)
    if cur:
        params.append("".join(cur).strip())

    type_sig = []
    for raw in params:
        if not raw:
            continue
        # Drop a leading IN / OUT / INOUT / VARIADIC qualifier
        m_mode = re.match(r"(?i)^(IN|OUT|INOUT|VARIADIC)\b\s+", raw)
        mode = "IN"
        if m_mode:
            mode = m_mode.group(1).upper()
            raw = raw[m_mode.end():]
        # OUT params don't participate in overload resolution
        if mode == "OUT":
            continue
        # Drop DEFAULT clause if present (everything after first DEFAULT)
        raw = re.split(r"(?i)\s+DEFAULT\s+", raw, maxsplit=1)[0].strip()
        # Now we have either "name type" or just "type"; PostgreSQL accepts
        # both.  A single token is the type.  With two or more, the first is
        # taken as the name and the rest as the type, so an unnamed
        # multi-word type such as `double precision` is read as the type
        # PRECISION.
        tokens = raw.split(None, 1)
        if len(tokens) == 1 or MULTIWORD_TYPE_RE.match(raw):
            # An unnamed parameter whose type is one word, or one of the
            # types spelled in several words (DOUBLE PRECISION, ...).
            type_text = raw
        else:
            type_text = tokens[1]
        # Normalise: uppercase, collapse whitespace, normalise common aliases
        type_text = re.sub(r"\s+", " ", type_text.strip()).upper()
        type_text = normalise_type(type_text)
        type_sig.append(type_text)
    return (name, tuple(type_sig))


# Types PostgreSQL spells in more than one word.  An unnamed parameter of one
# of these must not have its first word read as a parameter name.
MULTIWORD_TYPE_RE = re.compile(
    r"(?i)^(DOUBLE\s+PRECISION|CHARACTER\s+VARYING|BIT\s+VARYING"
    r"|(TIMESTAMP|TIME)(\s*\(\s*\d+\s*\))?\s+WITH(OUT)?\s+TIME\s+ZONE)\b")


# Spellings PostgreSQL treats as the same type, mapped to one name.
TYPE_ALIASES = {
    "INT": "INTEGER",
    "INT4": "INTEGER",
    "INT8": "BIGINT",
    "INT2": "SMALLINT",
    "FLOAT": "DOUBLE PRECISION",
    "FLOAT8": "DOUBLE PRECISION",
    "FLOAT4": "REAL",
    "BOOL": "BOOLEAN",
    "DECIMAL": "NUMERIC",
    "TIMESTAMPTZ": "TIMESTAMP WITH TIME ZONE",
    "TIMETZ": "TIME WITH TIME ZONE",
    "CHARACTER VARYING": "VARCHAR",
}


def normalise_type(t: str) -> str:
    """Normalise a type name for overload-equivalence comparison."""
    # Strip array dimension specifiers like INT[5] → INTEGER[]
    t = re.sub(r"\[\s*\d*\s*\]", "[]", t)
    # Strip numeric precision like NUMERIC(10,2) → NUMERIC
    t = re.sub(r"\(\s*\d+\s*(,\s*\d+\s*)?\)", "", t)
    # Apply alias map (must do AFTER stripping array brackets if the array
    # element type has an alias, e.g. INT[] → INTEGER[]).
    is_array = t.endswith("[]")
    base = t[:-2].strip() if is_array else t
    base = TYPE_ALIASES.get(base, base)
    return base + ("[]" if is_array else "")


def parse_table_name(stmt: str):
    """Given a CREATE TABLE statement, return the table name (lowercased)
    or None.  Handles IF NOT EXISTS."""
    s = strip_leading(stmt)
    m = re.match(
        r"CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?([a-z0-9_.]+)",
        s, re.IGNORECASE,
    )
    return m.group(1).lower() if m else None


# --- Scanning ------------------------------------------------------------

def scan_file(path: Path):
    """Walk one file, returning (per_file_issues, function_defs, table_defs).

    per_file_issues: list of (kind, message) for same-file collisions.
    function_defs:   list of (name, type_sig, line) — for cross-file scan.
    table_defs:      list of (name, line) — for cross-file scan.
    """
    text = path.read_text()

    def line_of(offset: int) -> int:
        return text.count("\n", 0, offset) + 1

    seen_funcs_in_file = defaultdict(list)
    seen_tables_in_file = defaultdict(list)
    all_funcs = []
    all_tables = []

    for start, stmt in find_statements(text):
        sig = parse_function_signature(stmt)
        if sig is not None:
            line = line_of(start)
            seen_funcs_in_file[sig].append(line)
            all_funcs.append((sig[0], sig[1], line))
            continue
        tbl = parse_table_name(stmt)
        if tbl is not None:
            line = line_of(start)
            seen_tables_in_file[tbl].append(line)
            all_tables.append((tbl, line))

    issues = []
    for (name, type_sig), lines in seen_funcs_in_file.items():
        if len(lines) > 1:
            sig_str = "(" + ", ".join(type_sig) + ")"
            issues.append((
                "function-collision",
                f"{name}{sig_str} defined {len(lines)}× at lines {lines}",
            ))
    for name, lines in seen_tables_in_file.items():
        if len(lines) > 1:
            issues.append((
                "table-collision",
                f"CREATE TABLE {name} declared {len(lines)}× at lines {lines}",
            ))
    return issues, all_funcs, all_tables


def cross_file_issues(per_file_funcs, per_file_tables):
    """Find function/table definitions that appear in more than one file
    with the same (name, signature).

    per_file_funcs:  dict[path] → list of (name, type_sig, line)
    per_file_tables: dict[path] → list of (name, line)

    Returns list of (kind, message) tuples.  main() counts them as issues,
    so they make the exit status 1, though some are deliberate (a runtime
    module redefining a function the extension script also creates).
    """
    func_index = defaultdict(list)   # (name, type_sig) → [(path, line), ...]
    table_index = defaultdict(list)  # name → [(path, line), ...]

    for path, funcs in per_file_funcs.items():
        for name, type_sig, line in funcs:
            func_index[(name, type_sig)].append((path, line))
    for path, tables in per_file_tables.items():
        for name, line in tables:
            table_index[name].append((path, line))

    issues = []
    for (name, type_sig), locs in func_index.items():
        # locs is [(path, line), ...].  Cross-file requires distinct paths.
        files = set(p for p, _ in locs)
        if len(files) > 1:
            sig_str = "(" + ", ".join(type_sig) + ")"
            locs_str = ", ".join(f"{p}:{l}" for p, l in sorted(locs))
            issues.append((
                "cross-file-function-collision",
                f"{name}{sig_str} defined in {len(files)} files: {locs_str}",
            ))
    for name, locs in table_index.items():
        files = set(p for p, _ in locs)
        if len(files) > 1:
            locs_str = ", ".join(f"{p}:{l}" for p, l in sorted(locs))
            issues.append((
                "cross-file-table-collision",
                f"CREATE TABLE {name} declared in {len(files)} files: {locs_str}",
            ))
    return issues


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("paths", nargs="+", help="SQL files to lint")
    parser.add_argument("--quiet", action="store_true",
                        help="Print only files with issues")
    parser.add_argument("--cross-file", action="store_true",
                        help="Also report cross-file collisions (same name + "
                             "signature in multiple files).  Off by default "
                             "because the sql/extension/*.sql stubs that "
                             "sql/modules/*.sql overrides are intentional "
                             "cross-file duplicates, many of them.  "
                             "Use this flag during focused dup-hunts.")
    args = parser.parse_args()

    total_issues = 0
    files_with_issues = 0
    per_file_funcs = {}
    per_file_tables = {}

    for raw in args.paths:
        path = Path(raw)
        if not path.exists():
            print(f"{path}: not found", file=sys.stderr)
            return 2
        issues, funcs, tables = scan_file(path)
        per_file_funcs[str(path)] = funcs
        per_file_tables[str(path)] = tables
        if not issues:
            if not args.quiet:
                print(f"OK   {path}")
            continue
        files_with_issues += 1
        total_issues += len(issues)
        print(f"FAIL {path}: {len(issues)} same-file issue(s)")
        for kind, msg in sorted(issues):
            print(f"     [{kind}] {msg}")

    # Cross-file scan (opt-in via --cross-file)
    if args.cross_file:
        cross = cross_file_issues(per_file_funcs, per_file_tables)
        if cross:
            print(f"\n--- Cross-file collisions ({len(cross)}) ---")
            for kind, msg in sorted(cross):
                print(f"  [{kind}] {msg}")
            total_issues += len(cross)

    if total_issues:
        print(f"\n{total_issues} issue(s) total")
        return 1
    if not args.quiet:
        print(f"\nNo collisions found across {len(args.paths)} file(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
