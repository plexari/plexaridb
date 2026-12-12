#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-restricted-session.sh -- a restricted session reaches no session
# state, no SQL text and no shared catalog, and every route asks one test.
#
# THE CLASS
#
# A confined session -- a tenant under a scope setting, a tenant role under
# row security, or a session running under a switched identity (SET ROLE,
# SET SESSION AUTHORIZATION) -- can climb out of its confinement through:
# - CALL set_config('role', ...) / ('session_authorization', ...) through a
#   procedure CALL, the count-pushdown CALL route, or the pdb_sql / APOC
#   SQL-text runners, restoring the login role and its privileges;
# - an administrative Cypher command (CREATE/DROP DATABASE, CREATE/DROP
#   PROCEDURE, CREATE/DROP CONSTRAINT, CREATE/DROP INDEX, TERMINATE
#   TRANSACTIONS, ANALYZE GRAPH) that writes a catalog every tenant shares
#   or reaches another session;
# - SHOW TRANSACTIONS or SHOW DATABASES reading another tenant's sessions
#   or graph names.
# A route with its own test can miss a kind of confinement: one that
# tests only pdb_engine_scope_set misses an identity switch and row
# security, which leave it false.  So every route asks one test.
#
# THE RULE (src/query/, src/engine/storage/, src/include/)
#
# 1. pdb_session_restricted (src/query/cypher/cypher_exec.c) is the one
#    test, and it is the three arms: pdb_session_confined -- itself
#    pdb_engine_scope_set (a scope setting) and pdb_row_security_confines
#    (row security on a graph table, not through FORCE on the owner) -- and
#    pdb_identity_switched (SET ROLE in effect, or a session user other than
#    the authenticated one).
# 2. Every route that reaches session state, SQL text or a shared catalog
#    consults pdb_session_restricted, and pdb_engine_scope_set is consulted
#    only inside pdb_session_confined and inside the scope readers that
#    need the settings alone (the admit list, the fingerprint).  The routes:
#    call_function_sql, cypher_scope_admit_function, the count-pushdown CALL
#    route (try_count_call_pushdown), pdb_refuse_sql_text_under_scope, the
#    user-procedure lookup in exec_call.  The one exception is the LOAD
#    guard (load_require_read_server_files), which consults
#    pdb_session_confined: a server file belongs to no tenant, and a bare
#    SET ROLE reads it only with the role's own grants.  pdb_session_confined
#    is consulted nowhere else, so a new route defaults to the restricted
#    test.
# 3. The admin gate: cypher_check_allowed_operations decides through
#    cypher_plan_first_restricted, and cypher_plan_restricted_use classifies
#    every CypherPlanTag with no default (an unclassified tag is refused).
# 4. SHOW DATABASES and SHOW TRANSACTIONS, the two CYP_RESTRICTED_CONFINE
#    nodes, each test pdb_session_restricted in their executor and narrow
#    what they read.
# 5. The confined reads of a withheld catalog (a graph's id, a UDF's body)
#    run through pdb_read_as_owner, never a plain caller-role SPI.
#
# Exit 0 when clean, 1 with the offending lines otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

PLAN_H = "src/query/cypher/cypher_plan.h"
PLANNER = "src/query/cypher/cypher_planner.c"
EXEC = "src/query/cypher/cypher_exec.c"
FUNC = "src/query/cypher/cypher_func.c"
STORE = "src/engine/storage/plexaridb.c"

def strip(text):
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j])); i = j
        elif text.startswith("//", i):
            j = text.find("\n", i); j = n if j < 0 else j
            out.append(" " * (j - i)); i = j
        elif text[i] in "\"'":
            q = text[i]; j = i + 1
            while j < n and text[j] != q and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(q + " " * max(j - i - 2, 0) + (q if j - i >= 2 else "")); i = j
        else:
            out.append(text[i]); i += 1
    return "".join(out)

def functions(text):
    out = []
    for m in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)\(", text, re.M):
        brace = text.find("{", m.end()); semi = text.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue
        depth = 0
        for j in range(brace, len(text)):
            if text[j] == "{": depth += 1
            elif text[j] == "}":
                depth -= 1
                if depth == 0:
                    out.append((m.group(1), brace, j + 1)); break
    return out

def body(text, name):
    for n, s, e in functions(text):
        if n == name:
            return text[s:e]
    return None

bad = []
store = strip(open(STORE, encoding="utf-8").read())
execc = strip(open(EXEC, encoding="utf-8").read())
func = strip(open(FUNC, encoding="utf-8").read())
planner = strip(open(PLANNER, encoding="utf-8").read())
plan_h = strip(open(PLAN_H, encoding="utf-8").read())

# Every tracked C source under the real source tree (the flat src/ dirs
# beside it are build cruft).
import subprocess
SOURCES = []
for fp in subprocess.run(["git", "ls-files", "src/engine", "src/services",
                          "src/query", "src/runtime"],
                         capture_output=True, text=True, check=True).stdout.split():
    if fp.endswith(".c"):
        SOURCES.append((fp, strip(open(fp, encoding="utf-8", errors="replace").read())))

# 1. The predicate is the three arms: confined (scope, row security) or
#    a switched identity.
for fn, arms in (("pdb_session_confined",
                  ("pdb_engine_scope_set", "pdb_row_security_confines")),
                 ("pdb_session_restricted",
                  ("pdb_session_confined", "pdb_identity_switched"))):
    pred = body(execc, fn) or ""
    if not pred:
        bad.append(f"{EXEC}: {fn} not found")
        continue
    for arm in arms:
        if arm + "(" not in pred:
            bad.append(f"{EXEC}: {fn} omits {arm}")

# 2. Every route consults the predicate; pdb_engine_scope_set stays inside
#    the predicate and the scope-only readers.
ROUTES = {
    (EXEC, "call_function_sql"),
    (EXEC, "try_count_call_pushdown"),
    (EXEC, "pdb_refuse_sql_text_under_scope"),
    (EXEC, "exec_call"),
    (FUNC, "cypher_scope_admit_function"),
}
for path, fn in ROUTES:
    t = execc if path == EXEC else func
    b = body(t, fn)
    if b is None:
        bad.append(f"{path}: {fn} not found")
    elif "pdb_session_restricted(" not in b:
        bad.append(f"{path}: {fn} does not consult pdb_session_restricted")

# LOAD is gated on the confined session, and only LOAD: every other route
# takes the restricted test.
load = body(execc, "load_require_read_server_files")
if load is None:
    bad.append(f"{EXEC}: load_require_read_server_files not found")
elif "pdb_session_confined(" not in load:
    bad.append(f"{EXEC}: load_require_read_server_files does not consult "
               f"pdb_session_confined")
CONFINED_OK = {"pdb_session_confined", "pdb_session_restricted",
               "load_require_read_server_files"}
for fp, t in SOURCES:
    if "pdb_session_confined" not in t:
        continue
    for fn, s0, e0 in functions(t):
        if fn in CONFINED_OK:
            continue
        if re.search(r"\bpdb_session_confined\s*\(", t[s0:e0]):
            line = t.count("\n", 0, s0) + 1
            bad.append(f"{fp}:{line}: {fn} consults pdb_session_confined; "
                       f"only LOAD may -- a route must take "
                       f"pdb_session_restricted")

# pdb_engine_scope_set may be called only inside pdb_session_confined and
# the scope-only readers (the admit list skips the nested runners, the
# fingerprint keys a cache, and the CALL readers' admission refuses under
# any scope setting -- reached only from cypher_scope_admit_call, which
# asks pdb_session_restricted first); anywhere else a restricted route
# would miss an identity switch or row security.
ALLOWED_SCOPE_SET = {"pdb_session_confined", "cypher_scope_admit_function",
                     "cypher_exec_scope_fingerprint", "pdb_engine_scope_set",
                     "scope_reader_admitted"}
for path, text in SOURCES:
    if "pdb_engine_scope_set" not in text:
        continue
    for fn, s, e in functions(text):
        if fn in ALLOWED_SCOPE_SET:
            continue
        if re.search(r"\bpdb_engine_scope_set\s*\(", text[s:e]):
            line = text.count("\n", 0, s) + 1
            bad.append(f"{path}:{line}: {fn} calls pdb_engine_scope_set directly; "
                       f"a restricted route must call pdb_session_restricted")

# 3. The admin gate.
chk = body(execc, "cypher_check_allowed_operations") or ""
if "cypher_plan_first_restricted(plan" not in chk:
    bad.append(f"{EXEC}: cypher_check_allowed_operations does not gate on "
               f"cypher_plan_first_restricted")
if "pdb_session_restricted(" not in chk:
    bad.append(f"{EXEC}: cypher_check_allowed_operations does not test "
               f"pdb_session_restricted before the admin gate")

use = body(planner, "cypher_plan_restricted_use") or ""
if not use:
    bad.append(f"{PLANNER}: cypher_plan_restricted_use not found")
else:
    if re.search(r"\bdefault\s*:", use):
        bad.append(f"{PLANNER}: cypher_plan_restricted_use has a default; "
                   f"every CypherPlanTag must be named")
    em = re.search(r"typedef enum CypherPlanTag\s*\{(.*?)\}\s*CypherPlanTag;", plan_h, re.S)
    tags = re.findall(r"\b(CYP_PLAN_[A-Z0-9_]+)\b", em.group(1)) if em else []
    if not tags:
        bad.append(f"{PLAN_H}: CypherPlanTag not found")
    named = set(re.findall(r"case\s+(CYP_PLAN_[A-Z0-9_]+)\s*:", use))
    for t in tags:
        if t not in named:
            bad.append(f"{PLANNER}: {t} is not classified by "
                       f"cypher_plan_restricted_use")

# 4. The two confined executors test the predicate.
for fn in ("exec_show_databases", "exec_show_transactions"):
    b = body(execc, fn) or ""
    if not b:
        bad.append(f"{EXEC}: {fn} not found")
    elif "pdb_session_restricted(" not in b:
        bad.append(f"{EXEC}: {fn} does not confine on pdb_session_restricted")

# 5. The confined catalog reads run as the owner.
for fn, what in (("exec_use_graph", "the graph id"),
                 ("cypher_call_udf", "the UDF body")):
    t = execc if fn == "exec_use_graph" else strip(open("src/query/cypher/cypher_udf.c", encoding="utf-8").read())
    b = body(t, fn) or ""
    if not b:
        bad.append(f"{fn}: not found")
    elif "pdb_read_as_owner(" not in b:
        bad.append(f"{fn}: reads {what} without pdb_read_as_owner")

if bad:
    print("check-restricted-session: a confined session may reach out:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-restricted-session: OK (one predicate of three arms; every "
      "route, the admin gate and the confined reads consult it)")
PY
