#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-test-cluster-roles.sh — no regress test's output depends on roles
# another test made.
#
# Each regress test owns its database, but roles belong to the whole
# cluster, and test/run_regress.sh runs several tests at once against one
# server.  So a test that lists or counts roles sees whatever roles the
# tests beside it have made at that moment, and a test that grants a role
# to the superuser it runs as changes that superuser for every other test.
# Its expected output then holds only when it runs alone.  This gate
# flags, in test/sql/:
#
#   1. A read of pg_roles, pg_authid or pg_auth_members whose statement
#      names no role: no rolname compared with a name or a pattern, and no
#      role identifier compared with a given one (oid, roleid or member).
#   2. A call of a function that returns rows for every role in the
#      cluster, listed in PER_ROLE_FUNCTIONS with the column that names
#      the role, whose statement does not filter on that column.  A
#      statement that keeps only rows not about a role (named conditions
#      that are not per role, with no OR to let others through) passes too.
#   3. A grant of role membership to CURRENT_USER, SESSION_USER,
#      CURRENT_ROLE or postgres, the superuser the tests run as.  A test
#      grants a role to a role of its own, made for it.  A grant of a
#      privilege on an object (GRANT ... ON ...) is held by the test's own
#      database and is not flagged.
#
# A statement here is the text between two semicolons outside quotes and
# comments, so each statement of a function body or DO block is judged
# on its own.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import glob, re, sys

# Functions that return rows for every role in the cluster: the function
# name, the column whose leading word names the role, and the prefix of
# the conditions that are about a role.  pdb_masking_view_check reports
# its tenant conditions once for every role that can read the view.
PER_ROLE_FUNCTIONS = {
    "pdb_masking_view_check": ("detail", "tenant"),
}

# Statements allowed to break a rule, as (file, a substring of the
# statement, the reason).  None is needed today.
ALLOWED = []

ROLE_CATALOG = re.compile(r"\bpg_(roles|authid|auth_members)\b", re.I)
ROLE_NAMED = re.compile(
    r"\brolname\s*(=|IN\b|LIKE\b|~)"
    r"|\b(oid|roleid|member)\s*=(?!=)"
    r"|=\s*[\w.]*\b(oid|roleid|member|relowner)\b",
    re.I)
MEMBERSHIP_TO_SELF = re.compile(
    r"\bGRANT\b(?:(?!\bON\b)[^;])*?\bTO\s+"
    r"(CURRENT_USER|SESSION_USER|CURRENT_ROLE|\"?postgres\"?)\b",
    re.I | re.S)


def statements(text):
    """Split SQL text at semicolons outside quotes and comments.

    Returns (line, kept, bare) per statement: the line it starts on, its
    text with comments removed, and that text with quoted strings blanked
    as well, so a catalog's name inside a string is not read as a read.
    """
    out = []
    kept, bare = [], []
    i, n, line, start = 0, len(text), 1, 1
    while i < n:
        c = text[i]
        if c == "-" and text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        if c == "/" and text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            line += text.count("\n", i, j)
            i = j
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'":
                    if j + 1 < n and text[j + 1] == "'":
                        j += 2
                        continue
                    break
                j += 1
            lit = text[i:j + 1]
            kept.append(lit)
            bare.append("''")
            line += lit.count("\n")
            i = j + 1
            continue
        if c == ";":
            out.append((start, "".join(kept), "".join(bare)))
            kept, bare = [], []
            i += 1
            start = line
            continue
        if c == "\n":
            line += 1
            if not "".join(kept).strip():
                start = line
        kept.append(c)
        bare.append(c)
        i += 1
    if "".join(kept).strip():
        out.append((start, "".join(kept), "".join(bare)))
    return out


def per_role_filtered(kept, column, prefix):
    if re.search(r"(split_part\s*\(\s*)?\b%s\b\s*(\)\s*)?(=|IN\b|LIKE\b|~)" % column,
                 kept, re.I) or re.search(r"split_part\s*\(\s*%s\b" % column, kept, re.I):
        return True
    if re.search(r"\bOR\b", kept, re.I):
        return False
    if re.search(r"\bcondition\s+NOT\s+LIKE\s+'%s %%'" % prefix, kept, re.I):
        return True
    chosen = re.findall(r"\bcondition\s*(?:=\s*('(?:[^']|'')*')|IN\s*\(([^)]*)\))", kept, re.I)
    if not chosen:
        return False
    for one, many in chosen:
        for lit in re.findall(r"'((?:[^']|'')*)'", one or many):
            if lit.startswith(prefix):
                return False
    return True


problems = []
for path in sorted(glob.glob("test/sql/*.sql")):
    text = open(path, encoding="utf-8").read()
    for line, kept, bare in statements(text):
        found = []
        if ROLE_CATALOG.search(bare) and not ROLE_NAMED.search(bare):
            found.append("reads %s without naming a role"
                         % ROLE_CATALOG.search(bare).group(0))
        for fn, (column, prefix) in PER_ROLE_FUNCTIONS.items():
            if re.search(r"\b%s\s*\(" % fn, bare, re.I) and \
               not per_role_filtered(kept, column, prefix):
                found.append("calls %s, which returns a row per role, without "
                             "filtering %s to the test's own roles" % (fn, column))
        m = MEMBERSHIP_TO_SELF.search(kept)
        if m:
            found.append("grants a role to %s, the superuser every test runs as"
                         % m.group(1))
        for why in found:
            if any(path == f and s in kept for f, s, _ in ALLOWED):
                continue
            problems.append("%s:%d: %s" % (path, line, why))

stale = [(f, s) for f, s, _ in ALLOWED
         if not any(s in kept for _, kept, _ in statements(open(f).read()))]

if problems or stale:
    for p in problems:
        print("FAIL: " + p)
    for f, s in stale:
        print("FAIL: %s: the exception %r matches no statement; remove it" % (f, s))
    print("      Roles belong to the whole cluster and several regress tests run")
    print("      at once: name the test's own roles (prefixed) in the filter, and")
    print("      grant a role to a role the test made, never to the superuser.")
    sys.exit(1)
print("OK: no regress test lists roles it did not make, or grants one to the superuser.")
PY
