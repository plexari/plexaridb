#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-no-stored-credentials.sh -- no table the extensions' SQL creates
# keeps a credential, and no enterprise function takes or returns one.
#
# THE CLASS
#
# A credential in an ordinary table is read by every role granted the
# table, by row security's exemptions, and by anyone holding a dump.  One
# kept as a hash cannot be presented to the server it is for; one kept as
# plain text is exposed.  A credential the extension must present to
# another server lives in PostgreSQL's own store instead, a user mapping
# (pg_user_mapping), which shows it only to the mapped role and a
# superuser.
#
# The enterprise extension's SIEM export holds no key either: the worker
# that sends to a SIEM reads the key from its own environment, so no
# enterprise function needs to take one (where its call's text reaches the
# statement log) or hand one out.
#
# THE RULE (every .sql file under sql/ and enterprise/sql/, comments left
# out; the generated install bundles, under sql/extension/versions/ and at
# enterprise/plexaridb_enterprise--*.sql, are not read)
#
# No table created by CREATE TABLE, and no column created there or by
# ALTER TABLE ... ADD COLUMN, has a name that says it holds a credential:
# password, passwd, secret, token, credential, api_key or apikey.  Under
# enterprise/sql/, no argument of CREATE FUNCTION or CREATE PROCEDURE,
# and no column of a RETURNS TABLE, has such a name either.  (The core's
# functions may: a credential the core presents is passed once to the
# function that puts it in a user mapping.)  A name that matches without
# holding one goes in EXEMPT with its reason; an exemption that matches
# nothing fails, so the list does not outlive it.
#
# The rule reads names: a credential kept under an innocent name, or in a
# JSON document, is not seen.  A tree without enterprise/ is checked on
# sql/ alone.
#
# Pass a repository root to check another tree (scripts/check-rule-teeth.sh
# does, on a mutated copy).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import glob, os, re, sys

root = sys.argv[1]

# (file, table, column or None for the table's own name) -> why it holds
# no credential; for a function, (file, "function NAME", argument).
EXEMPT = {
    ("enterprise/sql/200_audit_integrity.sql", "pdb_audit_seal", "signed_token"):
        "a seal signed with the vendor's private key and checked against the "
        "public key the extension carries: it attests, it opens nothing",
    ("enterprise/sql/400_audit_siem.sql", "pdb_siem_delivery_log", "lease_token"):
        "a random id naming which worker's pull a batch belongs to, so a late "
        "acknowledgement is refused; acknowledging still needs EXECUTE",
    ("enterprise/sql/400_audit_siem.sql", "function pdb_siem_ack_batch", "p_lease_token"):
        "the delivery lease id above, not a credential",
    ("enterprise/sql/400_audit_siem.sql", "function pdb_siem_pending_batch", "lease_token"):
        "the delivery lease id above, handed to the worker that pulled the batch",
    ("enterprise/sql/050_license.sql", "function pdb_jwt_verify_rs256", "token"):
        "a signed license or seal to verify against a public key, never stored "
        "or presented by this function",
    ("enterprise/sql/200_audit_integrity.sql", "function pdb_audit_seal_install", "p_token"):
        "the signed seal stored in pdb_audit_seal.signed_token, above",
}

CRED = re.compile(r"(password|passwd|secret|token|credential|api_?key)", re.I)
CREATE = re.compile(r"\bCREATE\s+(?:(?:GLOBAL\s+|LOCAL\s+)?(?:TEMP|TEMPORARY)\s+|UNLOGGED\s+)?TABLE\s+"
                    r"(?:IF\s+NOT\s+EXISTS\s+)?([\w.\"]+)\s*\(", re.I)
ADD = re.compile(r"\bALTER\s+TABLE\s+(?:IF\s+EXISTS\s+)?(?:ONLY\s+)?([\w.\"]+)\s+ADD\s+(?:COLUMN\s+)?"
                 r"(?:IF\s+NOT\s+EXISTS\s+)?([\w\"]+)", re.I)
NOT_COLUMN = {"CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN", "EXCLUDE", "LIKE"}
FUNCTION = re.compile(r"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+([\w.\"]+)\s*\(", re.I)
RETURNS_TABLE = re.compile(r"\s*RETURNS\s+TABLE\s*\(", re.I)
ARG_MODES = {"IN", "OUT", "INOUT", "VARIADIC"}


def strip(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"--[^\n]*", "", t)


def bare(name):
    return name.split(".")[-1].strip('"').lower()


def balanced(t, start):
    """The index just past the parenthesis closing the one before start."""
    i, depth = start, 1
    while i < len(t) and depth:
        depth += {"(": 1, ")": -1}.get(t[i], 0)
        i += 1
    return i


def entries(body):
    """The top-level comma-separated entries of a parenthesised list."""
    out, depth, cur = [], 0, ""
    for ch in body:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur)
            cur = ""
        else:
            cur += ch
    out.append(cur)
    return out


def arguments(body):
    """The named arguments of a function's argument list or RETURNS TABLE:
    an entry is [mode] [name] type [DEFAULT ...], and an entry of one word
    is a type alone."""
    names = []
    for entry in entries(body):
        words = entry.split()
        if words and words[0].upper() in ARG_MODES:
            words = words[1:]
        if len(words) >= 2 and words[1].upper() not in ("DEFAULT", "="):
            names.append(bare(words[0]))
    return names


def columns(body):
    """The column names of a CREATE TABLE body: its top-level entries."""
    names = []
    for entry in entries(body):
        words = entry.split()
        if words and words[0].upper() not in NOT_COLUMN:
            names.append(bare(words[0]))
    return names


files = sorted(f for f in glob.glob(os.path.join(root, "sql", "**", "*.sql"), recursive=True)
               if os.sep + "versions" + os.sep not in f)
enterprise = sorted(glob.glob(os.path.join(root, "enterprise", "sql", "**", "*.sql"), recursive=True))
files += enterprise
found = []
for path in files:
    rel = os.path.relpath(path, root)
    t = strip(open(path, encoding="utf-8", errors="replace").read())
    if path in enterprise:
        for m in FUNCTION.finditer(t):
            fn = bare(m.group(1))
            i = balanced(t, m.end())
            args = arguments(t[m.end():i - 1])
            r = RETURNS_TABLE.match(t, i)
            if r:
                args += arguments(t[r.end():balanced(t, r.end()) - 1])
            for arg in args:
                if CRED.search(arg):
                    found.append((rel, "function " + fn, arg))
    for m in CREATE.finditer(t):
        table = bare(m.group(1))
        i = balanced(t, m.end())
        if CRED.search(table):
            found.append((rel, table, None))
        for col in columns(t[m.end():i - 1]):
            if CRED.search(col):
                found.append((rel, table, col))
    for m in ADD.finditer(t):
        col = bare(m.group(2))
        if col.upper() not in NOT_COLUMN and CRED.search(col):
            found.append((rel, bare(m.group(1)), col))

bad = []
for rel, table, col in found:
    if (rel, table, col) in EXEMPT:
        continue
    if table.startswith("function "):
        what = f"{table}, argument or result column {col},"
    else:
        what = f"table {table}" if col is None else f"column {table}.{col}"
    bad.append(f"  {rel}: {what} is named like a credential")
# An exemption for a file under enterprise/ can go stale only where that
# tree is.
for key in sorted(set(EXEMPT) - set(found), key=str):
    if key[0].startswith("enterprise/") and not enterprise:
        continue
    bad.append(f"  EXEMPT names {key}, which no longer exists: take the entry out")

if bad:
    print("check-no-stored-credentials: a table or an enterprise function may carry a credential:")
    print("\n".join(bad))
    print("  Keep a credential the extension presents in a user mapping (CREATE USER MAPPING);")
    print("  a SIEM key stays with the worker that sends (enterprise/docs/siem-forwarding.md);")
    print("  or, for a name that holds none, add it to EXEMPT with its reason.")
    sys.exit(1)
print(f"check-no-stored-credentials: OK ({len(files)} files; no table, column or enterprise "
      f"function argument named like a credential)")
PY
