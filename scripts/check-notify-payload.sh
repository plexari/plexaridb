#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-notify-payload.sh -- no notification carries a change to whoever
# listens, and no write pays for one unasked.
#
# THE CLASS
#
# LISTEN needs no privilege: a notification reaches every session of the
# database that asked for its channel, whatever that session may read, row
# security and tenants included.  And a transaction that notifies holds a
# server-wide lock across its commit's flush, so writers that notify commit
# one at a time.  A trigger that sends every graph write's rows, properties
# included, on every write, whether anyone subscribed or not, leaks the
# graph to any listener and serializes every writer; so does a change log
# that pushes each change's ids, type and transaction.
#
# WHAT IT CHECKS
#
# Every pg_notify call and NOTIFY statement in the tracked SQL, C and Rust under
# sql/, src/, enterprise/ and bolt/src/ (comments and SQL string literals
# aside; the built version bundles are copies of the sources read here) is
# counted by the function it sits in.  Each function's count must match the
# reviewed list below, which says what its payload carries and why that is
# not a change of the graph.  A new call, or one more in a listed function,
# fails until it is reviewed and listed.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import os, re, subprocess, sys
from collections import Counter

# (file, function) -> (calls, what the payload carries)
REVIEWED = {
    ("sql/modules/optional/cdc.sql", "pdb_cdc_notify_trigger"): (3,
        "a wake-up after a change-log insert, behind plexaridb.cdc_notify: the topic or nothing"),
    ("enterprise/sql/200_audit_integrity.sql", "pdb_audit_check_and_alert"): (1,
        "an audit chain's integrity alert: its status, first broken id and counts"),
}

files = [f for f in subprocess.check_output(
    ["git", "ls-files", "sql", "src", "enterprise", "bolt/src"], text=True).split()
    if f.endswith((".sql", ".c", ".h", ".rs"))
    and not re.search(r"--\d[\d.]*\.sql$", f) and not f.startswith(("sql/generated/", "sql/extension/versions/"))]

def strip_sql(text):
    # -- comments and '...' literals out (their bytes kept as spaces, for offsets).
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("--", i):
            j = text.find("\n", i); j = n if j < 0 else j
            out.append(" " * (j - i)); i = j
        elif text[i] == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and j + 1 < n and text[j + 1] == "'":
                    j += 2; continue
                if text[j] == "'":
                    break
                j += 1
            out.append("'" + " " * max(0, j - i - 1) + "'"); i = j + 1
        else:
            out.append(text[i]); i += 1
    return "".join(out)

def strip_c(text):
    text = re.sub(r"/\*.*?\*/", lambda m: " " * len(m.group(0)), text, flags=re.S)
    return re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), text)

CALL = re.compile(r"\bpg_notify\s*\(|\bNOTIFY\s+[\w\"]+\s*[,;]", re.I)
SQL_FN = re.compile(r"\bFUNCTION\s+(?:[\w\"]+\.)?([\w\"]+)\s*\(", re.I)
C_FN = re.compile(r"^([A-Za-z_]\w*)\s*\(", re.M)
RUST_FN = re.compile(r"\bfn\s+(\w+)")

found = Counter()
where = {}
for f in files:
    try:
        raw = open(f, encoding="utf-8", errors="replace").read()
    except (IsADirectoryError, FileNotFoundError):
        continue
    is_sql = f.endswith(".sql")
    text = strip_sql(raw) if is_sql else strip_c(raw)
    for m in CALL.finditer(text):
        fre = SQL_FN if is_sql else RUST_FN if f.endswith(".rs") else C_FN
        fns = list(fre.finditer(text, 0, m.start()))
        fn = fns[-1].group(1).strip('"') if fns else "<file scope>"
        found[(f, fn)] += 1
        where.setdefault((f, fn), raw.count("\n", 0, m.start()) + 1)

bad = []
for key, n in sorted(found.items()):
    want = REVIEWED.get(key, (0, None))[0]
    if n != want:
        bad.append(f"{key[0]}:{where[key]}: {key[1]} sends {n} notification(s), "
                   f"{want} reviewed")
for key, (want, _) in sorted(REVIEWED.items()):
    # an enterprise entry in the public tree, which carries no enterprise/
    if key[0].startswith("enterprise/") and not os.path.isdir("enterprise"):
        continue
    if key not in found:
        bad.append(f"{key[0]}: {key[1]} is listed with {want} notification(s) and sends none: "
                   "update the list")
if bad:
    print("check-notify-payload: notifications outside the reviewed list:")
    for b in bad:
        print("  " + b)
    print("A notification reaches every session that LISTENs, whatever it may read, and "
          "serializes the commits that send it. Send no row data; list a reviewed call here.")
    sys.exit(1)
print(f"check-notify-payload: ok ({sum(found.values())} notifications in "
      f"{len(found)} functions, all reviewed)")
PY
