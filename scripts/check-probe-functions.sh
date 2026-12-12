#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-probe-functions.sh -- a test or script calls only functions that
# exist.
#
# THE CLASS
#
# When a function is removed, the scripts and tests that call it can stay
# green while testing nothing: a crash-safety probe counts "function does
# not exist" as a query that survived, an isolation spec's expected output
# records the same error for every permutation, and a TAP file skips
# itself when its first function is absent.
#
# THE RULE
#
# Every `pdb_*` name called -- followed by `(` -- in a probe is a
# function, procedure or aggregate that the SQL under sql/ or enterprise/
# defines (their test directories aside), or one the
# same file creates, or one of RUN_TIME below with the reason it is not
# SQL's to define.  A probe is a tracked file under scripts/ or test/
# (or enterprise/tools/) that sends SQL or Cypher:
# .sh .py .pl .pm .t .sql .spec.  The static checks (scripts/check-*.sh,
# scripts/check_*.py, scripts/test-check-*.sh) read the C source, not a
# database, and recorded outputs (expected/, results/, *.out) are not
# probes.
#
# Read from code: in .sql and .spec files `--` and /* */ comments are
# dropped (single-quoted literals kept, since a quoted Cypher statement
# calls what it names); in the others a line whose first non-blank
# character is `#` is dropped.  A name followed by `(` is a call; a table, view, type or
# access method the SQL creates (`INSERT INTO pdb_nodes (`) is not.
# The match is by name, not signature.  RUN_TIME only shrinks: an entry
# no probe calls, or that the SQL now defines, fails as stale.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${1:-$ROOT}"

unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
python3 -I - <<'PY'
import collections, os, re, subprocess, sys

# Called by probes, defined by no SQL: name -> why.
RUN_TIME = {
    "pdb_sql": "a Cypher function (src/query/cypher/cypher_exec.c), called inside Cypher text",
}

# The enterprise extension's functions and tables that a harness names only
# after it finds the extension available (test/fastpath/fastpath_diff.py's
# grants profile, and the TAP tests that skip where the extension is not
# installed): undefined in a tree that carries no enterprise/; where
# enterprise/ is present its SQL must define each.
ENTERPRISE_WHERE_PRESENT = {
    "pdb_enable_graph_rls", "pdb_disable_graph_rls",
    "pdb_grant_label", "pdb_grant_relationship",
    # test/tap/t/067_siem_fence_other_database.pl
    "pdb_siem_pending_batch", "pdb_siem_register_endpoint",
    # test/tap/t/071_enterprise_audit_restore.pl
    "pdb_audit_chain_config", "pdb_audit_chain_reset", "pdb_audit_integrity_attach",
    "pdb_audit_seal_export", "pdb_audit_shard_count", "pdb_audit_verify",
    "pdb_break_glass_close", "pdb_break_glass_open", "pdb_break_glass_report",
    # test/tap/t/078_enterprise_siem_restore.pl
    "pdb_siem_ack_batch", "pdb_siem_confirm_endpoint", "pdb_siem_endpoint_dispatch",
    "pdb_siem_metrics", "pdb_siem_replay", "pdb_siem_unconfirmed_endpoints",
}

def tracked(*paths):
    out = subprocess.run(["git", "ls-files", "-z", "--", *paths],
                         capture_output=True, check=True).stdout.decode()
    return [f for f in out.split("\0") if f]

SQL_TOKEN = re.compile(r"'(?:[^']|'')*'|--[^\n]*|/\*.*?\*/", re.S)

def sql_code(s):
    """SQL with its comments dropped; literals kept; line breaks kept."""
    return SQL_TOKEN.sub(lambda m: m.group(0) if m.group(0).startswith("'")
                         else "\n" * m.group(0).count("\n"), s)

def script_code(s):
    return re.sub(r"(?m)^[ \t]*#.*$", "", s)

DEF = re.compile(r"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE|AGGREGATE)\s+"
                 r"(?:\"?\w+\"?\s*\.\s*)?\"?(\w+)\"?\s*\(", re.I)
REL = re.compile(r"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:UNLOGGED\s+|TEMP(?:ORARY)?\s+)?"
                 r"(?:TABLE|VIEW|MATERIALIZED\s+VIEW|TYPE|SEQUENCE|DOMAIN|ACCESS\s+METHOD)\s+"
                 r"(?:IF\s+NOT\s+EXISTS\s+)?(?:\"?\w+\"?\s*\.\s*)?\"?(\w+)\"?", re.I)
SHELL_FN = re.compile(r"(?m)^[ \t]*(?:function[ \t]+)?(pdb_\w+)[ \t]*\(\s*\)")
CALL = re.compile(r"\b(pdb_\w+)\s*\(")

defined, relations = set(), set()
for f in tracked("sql", "enterprise"):
    if not f.endswith(".sql") or "/test/" in f:
        continue
    s = sql_code(open(f, encoding="utf-8", errors="replace").read())
    defined |= {m.group(1).lower() for m in DEF.finditer(s)}
    relations |= {m.group(1).lower() for m in REL.finditer(s)}

STATIC = re.compile(r"^scripts/(?:check-.*\.sh|check_.*\.py|test-check-.*\.sh)$")
OUTPUT = re.compile(r"(?:^|/)(?:expected|results|output_iso)/|\.out$")
EXT = (".sh", ".bash", ".py", ".pl", ".pm", ".t", ".sql", ".spec")

calls = collections.defaultdict(list)
for f in tracked("scripts", "test", "enterprise/tools"):
    if not f.endswith(EXT) or STATIC.match(f) or OUTPUT.search(f):
        continue
    try:
        raw = open(f, encoding="utf-8").read()
    except (UnicodeDecodeError, FileNotFoundError):
        continue
    s = sql_code(raw) if f.endswith((".sql", ".spec")) else script_code(raw)
    local = ({m.group(1).lower() for m in DEF.finditer(s)}
             | {m.group(1).lower() for m in REL.finditer(s)}
             | {m.group(1).lower() for m in SHELL_FN.finditer(s)})
    for m in CALL.finditer(s):
        name = m.group(1).lower()
        if name in local or name in relations:
            continue
        calls[name].append(f"{f}:{s.count(chr(10), 0, m.start()) + 1}")

bad = []
if os.path.isdir("enterprise"):
    for name in sorted(ENTERPRISE_WHERE_PRESENT - defined - relations):
        bad.append(f"ENTERPRISE_WHERE_PRESENT lists {name}, which enterprise/ does not define: drop the entry")
for name in sorted(calls):
    if name in defined or name in RUN_TIME:
        continue
    if name in ENTERPRISE_WHERE_PRESENT and not os.path.isdir("enterprise"):
        continue
    where = calls[name]
    more = f" (and {len(where) - 3} more)" if len(where) > 3 else ""
    bad.append(f"{name}() is called at {', '.join(where[:3])}{more}, and no SQL defines it")
for name in sorted(RUN_TIME):
    if name in defined:
        bad.append(f"RUN_TIME lists {name}, which the SQL now defines: drop the entry")
    elif name not in calls:
        bad.append(f"RUN_TIME lists {name}, which no probe calls any more: drop the entry")

if bad:
    print("check-probe-functions: a probe calls a function nothing defines.")
    print("  The call fails with 'function does not exist' and the probe, or its recorded")
    print("  output, passes on that error: it tests nothing.")
    for b in bad:
        print("  " + b)
    print("Fix: call the function that replaced it, or remove the probe (a test of a")
    print("removed surface goes with it); a function made at run time by something other")
    print("than SQL goes on RUN_TIME in scripts/check-probe-functions.sh with its reason.")
    sys.exit(1)
n = sum(len(v) for k, v in calls.items())
print(f"check-probe-functions: OK: {n} calls of {len(calls)} pdb_* functions in the probes, "
      f"each defined ({len(RUN_TIME)} at run time).")
PY
