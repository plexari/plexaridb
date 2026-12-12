#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-sql-scope-parsing.sh -- the scope settings are parsed by the
# engine's parsers, in C and in SQL alike.
#
# THE CLASS
#
# A setting parsed twice, once by the engine and once by a policy, can
# mean one thing to each.  A label policy that splits
# plexaridb.allowed_labels with string_to_array and no trim hides B under
# 'A, B' and shows rows under 'A,' where the engine raises; a write rule
# that compares allowed_operations with != 'read' lets 'READ' and
# 'read ' open every SQL write.  So the policies call the engine's parsers.
#
# THE RULE
#
# 1. Under sql/ (sql/extension/0*.sql, sql/modules/**), every
#    current_setting of plexaridb.allowed_labels, allowed_edge_types or
#    allowed_operations sits directly inside its wrapper --
#    pdb_scope_names('<setting>', current_setting('<setting>', ...)) or
#    pdb_scope_operations(...) -- or in pdb_scope_unset(...), or in a NULL /
#    '' guard.
# 2. No function is IMMUTABLE and reads current_setting (a plan would keep
#    a value a later SET LOCAL changed), and the two wrappers and
#    pdb_scope_unset are STABLE and PARALLEL SAFE.
# 3. pdb_enable_rls does not bake a setting's value into a policy: it
#    reads no current_setting into a variable or a format argument.
# 4. In C, only cypher_exec.c reads the scope settings' variables (the
#    GUC registration file defines them; the tenant write guard compares
#    the tenant string it stamps).
# 5. A row-security policy tests whether a setting is set only with
#    pdb_scope_unset(current_setting(...)), never with IS [NOT] NULL or
#    = '' on current_setting(...) or pdb_scope_names(...): in a CREATE
#    POLICY, and in a function that writes one.  PostgreSQL keeps no
#    statistics on a setting and takes 0.5% for each such test, so a scan
#    under the policies is planned at a few rows when every row passes,
#    and joins are ordered from the wrong side; pdb_scope_unset's support
#    function gives the planner the true share.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import subprocess
import sys

bad = []
LISTS = ("plexaridb.allowed_labels", "plexaridb.allowed_edge_types",
         "plexaridb.allowed_operations")
WRAPPER = {"plexaridb.allowed_labels": "pdb_scope_names",
           "plexaridb.allowed_edge_types": "pdb_scope_names",
           "plexaridb.allowed_operations": "pdb_scope_operations"}
files = sorted(glob.glob("sql/extension/0*.sql")) + \
    sorted(glob.glob("sql/modules/**/*.sql", recursive=True))

Q = r"'+"     # a quote, doubled inside a format string or not
for f in files:
    text = open(f).read()
    for m in re.finditer(r"current_setting\(\s*" + Q + r"(plexaridb\.allowed_\w+)" + Q, text):
        setting = m.group(1)
        if setting not in LISTS:
            continue
        before = text[max(0, m.start() - 160):m.start()]
        after = text[m.end():m.end() + 80]
        wrapped = re.search(WRAPPER[setting] + r"\(\s*" + Q + re.escape(setting) + Q +
                            r"\s*,\s*$", before)
        close = after.find(")")
        guarded = close >= 0 and re.match(r"\s*(IS\s+(NOT\s+)?NULL|!?=\s*'')",
                                          after[close + 1:], re.I)
        unset = re.search(r"pdb_scope_unset\(\s*$", before)
        if not (wrapped or guarded or unset):
            line = text.count("\n", 0, m.start()) + 1
            bad.append(f"{f}:{line}: current_setting('{setting}') read outside its wrapper "
                       f"({WRAPPER[setting]}('{setting}', current_setting(...))) or a NULL/'' guard")

HEAD = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(", re.I)


def statement_end(text, start):
    """The end of the statement at start, skipping comments and quotes."""
    i, n = start, len(text)
    while i < n:
        if text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        c = text[i]
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and text[j + 1:j + 2] == "'":
                    j += 2
                    continue
                if text[j] == "'":
                    break
                j += 1
            i = j + 1
            continue
        m = re.match(r"\$([A-Za-z_]*)\$", text[i:])
        if m:
            j = text.find(m.group(0), i + len(m.group(0)))
            i = n if j < 0 else j + len(m.group(0))
            continue
        if c == ";":
            return i
        i += 1
    return n


for f in files:
    text = open(f).read()
    for m in HEAD.finditer(text):
        end = statement_end(text, m.end())
        stmt = re.sub(r"--[^\n]*", " ", text[m.start():end])
        name = m.group(1).lower()
        if re.search(r"\bIMMUTABLE\b", stmt) and "current_setting(" in stmt:
            line = text.count("\n", 0, m.start()) + 1
            bad.append(f"{f}:{line}: {name} is IMMUTABLE and reads current_setting")
        if name in ("pdb_scope_names", "pdb_scope_operations", "pdb_scope_unset"):
            if not (re.search(r"\bSTABLE\b", stmt) and re.search(r"\bPARALLEL\s+SAFE\b", stmt)):
                bad.append(f"{f}: {name} must be STABLE PARALLEL SAFE")
        if name == "pdb_enable_rls":
            if re.search(r":=\s*current_setting\(", stmt) or \
                    re.search(r"quote_\w+\(\s*current_setting\(", stmt):
                bad.append(f"{f}: pdb_enable_rls bakes a setting's value into a policy; "
                           "policies read it at each query, through the wrapper")

# 5. A setting tested for unset in a policy, other than by pdb_scope_unset


def call_end(text, open_paren):
    """The index just past the parenthesis that closes the one at
    open_paren, or -1."""
    depth = 0
    for i in range(open_paren, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return i + 1
    return -1


UNSET_TEST = re.compile(r"\s*(IS\s+(NOT\s+)?NULL\b|(!=|<>|=)\s*'')", re.I)
POLICY_STMT = re.compile(r"CREATE\s+POLICY\b", re.I)
# The enterprise extension writes policies too: it is held to rule 5 alone.
policy_files = files + sorted(glob.glob("enterprise/sql/*.sql"))
for f in policy_files:
    text = open(f).read()
    spans = []
    for m in HEAD.finditer(text):
        end = statement_end(text, m.end())
        if POLICY_STMT.search(text[m.start():end]):
            spans.append((m.start(), end))
    for m in POLICY_STMT.finditer(text):
        if not any(a <= m.start() < b for a, b in spans):
            spans.append((m.start(), statement_end(text, m.end())))
    for a, b in spans:
        body = text[a:b]
        # the setting read bare, through the list parser, or inside a
        # coalesce or nullif that turns unset into '' or '' into NULL
        for c in re.finditer(r"\b(current_setting|pdb_scope_names|coalesce|nullif)\(", body, re.I):
            close = call_end(body, c.end() - 1)
            if close < 0:
                continue
            arg = body[c.end():close]
            if "plexaridb." not in arg:
                continue
            if c.group(1).lower() in ("coalesce", "nullif") and "current_setting(" not in arg:
                continue
            if UNSET_TEST.match(body, close):
                line = text.count("\n", 0, a + c.start()) + 1
                bad.append(f"{f}:{line}: a policy tests a setting with IS NULL or = ''; "
                           "write pdb_scope_unset(current_setting(...)), which the planner "
                           "can estimate")

# 4. C readers of the scope variables
VARS = re.compile(r"\bplexaridb_(allowed_labels|allowed_edge_types|allowed_operations|"
                  r"tenant_id|acl_node_predicate|acl_edge_predicate|acl_traversal_mode)\b")
ALLOWED_C = {
    "src/query/cypher/cypher_exec.c": "the engine's parsers and scope context",
    "src/runtime/guc/plexaridb_guc.c": "defines and registers the settings",
    "src/engine/storage/tenant_guard.c": "the write-side tenant stamp: compares and copies the "
                                         "tenant string, parses no list, renders no SQL",
    "src/engine/storage/edge_tenant_guard.c": "the write-side relationship guard: tests whether a "
                                              "tenant is set, parses no list, renders no SQL",
    "src/engine/storage/membership_guard.c": "the write-side membership guard: tests whether a "
                                             "tenant or user is set and records which, parses no "
                                             "list, renders no SQL",
    "src/engine/storage/edge_type_lock.c": "the type registry's registrant: copies the tenant "
                                           "string into the key it charges, parses no list, "
                                           "passes it as a parameter, renders no SQL",
}
for path in subprocess.run(["git", "ls-files", "src/*.c"], capture_output=True,
                           text=True, check=True).stdout.split():
    src = open(path).read()
    src = re.sub(r"/\*.*?\*/", " ", src, flags=re.S)
    src = re.sub(r"//[^\n]*", "", src)
    if not VARS.search(src):
        continue
    if path in ALLOWED_C:
        continue
    bad.append(f"{path}: reads a scope setting's variable; read the scope through "
               "cypher_exec.c (cypher_exec_scope_read, cypher_allowed_operations)")

if bad:
    print("check-sql-scope-parsing: a scope setting is read in a way these rules forbid:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-sql-scope-parsing: OK")
PY
