#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-scope-settings.sh -- a session that may not set a scope setting may
# neither change nor clear it, and a session under one is restricted.
#
# THE CLASS
#
# A setting that confines a session (plexaridb.tenant_id,
# current_user_id, the label, type and operation lists, the traversal
# mode) cannot be guarded by a PGC_USERSET definition with a check hook
# that refuses a SET by the wrong role.  PostgreSQL calls no check hook
# when it restores a reset value, so a tenant role could clear its own
# scope with RESET, SET ... TO DEFAULT or set_config(name, NULL), and
# RESET ALL and DISCARD ALL clear even a PGC_SUSET setting unless it
# carries GUC_NO_RESET_ALL.  And a session under any one of the settings
# (current_user_id alone, the traversal mode alone, an operations list)
# must count as restricted, or its Cypher reaches CALL set_config.
#
# THE RULE
#
# The scope settings are those the engine reads into a statement's scope
# (the "SCOPE: plexaridb.<name>" fields of CypherExecContext) and those a
# row-security policy reads (current_setting or pdb_scope_operations in an
# extension function that creates a policy), plus any setting
# pdb_engine_scope_set reads.  Each:
# 1. is defined (src/runtime/guc/plexaridb_guc.c) PGC_SUSET, with
#    GUC_NO_RESET_ALL in its flags and no check, assign or show hook;
# 2. is read by pdb_engine_scope_set (cypher_exec.c), directly, through
#    cypher_exec_scope_settings_set or through its parser
#    (cypher_allowed_operations), so a session under any of them is
#    restricted;
# 3. is named in the change-path matrix of test/sql/plexaridb_errors.sql
#    (w388_settings), which names no other.
# 4. No setting of the tree is defined with a check hook named
#    check_security_locked_guc, or any hook that grants by role.
#
# KNOWN LIMITS: a policy built in a function that creates no policy itself
# (a rule text handed to another function) is read only if the setting's
# name appears in the creating function's body.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
GUC = os.path.join(root, "src/runtime/guc/plexaridb_guc.c")
EXEC = os.path.join(root, "src/query/cypher/cypher_exec.c")
HDR = os.path.join(root, "src/query/cypher/cypher_exec.h")
TEST = os.path.join(root, "test/sql/plexaridb_errors.sql")
SQLS = sorted(glob.glob(os.path.join(root, "sql/extension/*.sql")))

bad = []


def strip_c_comments(src):
    """Blank comments (newlines kept) and character literals; strings stay."""
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if c == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == "\\" else 1
            out.append(src[i:j + 1])
            i = j + 1
        elif c == "'":
            j = i + 1
            while j < n and src[j] != "'":
                j += 2 if src[j] == "\\" else 1
            out.append("' '")
            i = j + 1
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j < 0 else j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def split_args(s):
    """Top-level comma split of a C argument list (strings and parens kept)."""
    args, depth, cur, i = [], 0, "", 0
    while i < len(s):
        c = s[i]
        if c == '"':
            j = i + 1
            while j < len(s) and s[j] != '"':
                j += 2 if s[j] == "\\" else 1
            cur += s[i:j + 1]
            i = j + 1
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        if c == "," and depth == 0:
            args.append(cur.strip())
            cur = ""
        else:
            cur += c
        i += 1
    if cur.strip():
        args.append(cur.strip())
    return args


def c_body(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None
    i, depth = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            depth += 1
        elif t[j] == "}":
            depth -= 1
            if depth == 0:
                return t[i:j + 1]
    return None


# The definitions: name -> (variable, context, flags, hooks).
guc = strip_c_comments(open(GUC).read())
defs = {}
for m in re.finditer(r"DefineCustom(String|Bool|Int|Enum|Real)Variable\s*\(", guc):
    i, depth = m.end(), 1
    j = i
    while depth and j < len(guc):
        if guc[j] == '"':
            j += 1
            while guc[j] != '"':
                j += 2 if guc[j] == "\\" else 1
        elif guc[j] == "(":
            depth += 1
        elif guc[j] == ")":
            depth -= 1
        j += 1
    args = split_args(guc[i:j - 1])
    name = re.match(r'"([^"]+)"', args[0]).group(1)
    kind = m.group(1)
    # String/Bool/Int/Real: name, short, long, &var, default, [min, max,] context, flags, check, assign, show
    ctx_i = 7 if kind in ("Int", "Real") else (6 if kind == "Enum" else 5)
    defs[name] = {
        "var": args[3].lstrip("&").strip(),
        "context": args[ctx_i],
        "flags": args[ctx_i + 1],
        "hooks": args[ctx_i + 2:ctx_i + 5],
    }
var_to_name = {d["var"]: n for n, d in defs.items()}

# The engine's scope settings.
hdr = open(HDR).read()
engine = set(re.findall(r"SCOPE:[^*\n]*?(plexaridb\.[a-z_]+)", hdr))

# What the restricted-session test reads.
ex = strip_c_comments(open(EXEC).read())
restricted = set()
for fn in ("pdb_engine_scope_set", "cypher_exec_scope_settings_set"):
    b = c_body(ex, fn)
    if b is None:
        bad.append(f"  {fn}: not found in cypher_exec.c")
        continue
    for v in re.findall(r"\b(plexaridb_[a-z_]+)\b", b):
        if v in var_to_name:
            restricted.add(var_to_name[v])
    # A setting read through its one parser.
    for parser in re.findall(r"\b(cypher_allowed_operations)\s*\(", b):
        pb = c_body(ex, parser) or ""
        for v in re.findall(r"\b(plexaridb_[a-z_]+)\b", pb):
            if v in var_to_name:
                restricted.add(var_to_name[v])

# The policies' settings: every extension function that creates a policy.
policy = set()
for path in SQLS:
    s = open(path).read()
    for m in re.finditer(r"CREATE OR REPLACE FUNCTION\s+([a-z_0-9.]+)\s*\(", s, re.I):
        q = re.compile(r"\$([A-Za-z_]*)\$").search(s, m.end())
        if q is None:
            continue
        close = s.find(q.group(0), q.end())
        body = s[q.end(): close if close > 0 else len(s)]
        if not re.search(r"CREATE POLICY", body):
            continue
        policy |= set(re.findall(r"current_setting\(\s*'(plexaridb\.[a-z_]+)'", body))
        policy |= set(re.findall(r"pdb_scope_operations\(\s*'(plexaridb\.[a-z_]+)'", body))

scope = engine | policy | restricted
if len(engine) < 6 or len(policy) < 4:
    bad.append(f"  the scope settings were not found (engine {sorted(engine)}, policies {sorted(policy)})")

# 1. The definitions.
for n in sorted(scope):
    d = defs.get(n)
    if d is None:
        bad.append(f"  {n}: a scope setting no DefineCustom*Variable call defines")
        continue
    if d["context"] != "PGC_SUSET":
        bad.append(f"  {n}: defined {d['context']}, not PGC_SUSET")
    if "GUC_NO_RESET_ALL" not in d["flags"]:
        bad.append(f"  {n}: its flags ({d['flags']}) lack GUC_NO_RESET_ALL")
    if any(h != "NULL" for h in d["hooks"]):
        bad.append(f"  {n}: defined with a hook ({', '.join(d['hooks'])})")
# 2. The restricted-session test.
for n in sorted(scope - restricted):
    bad.append(f"  {n}: a scope setting pdb_engine_scope_set does not read")
# 3. The matrix.
t = open(TEST).read()
m = re.search(r"INSERT INTO public\.w388_settings VALUES(.*?);\n", t, re.S)
named = set(re.findall(r"\('(plexaridb\.[a-z_]+)'", m.group(1))) if m else set()
if not named:
    bad.append("  plexaridb_errors.sql: the change-path matrix (w388_settings) is missing")
for n in sorted(scope - named):
    bad.append(f"  {n}: not in the change-path matrix of plexaridb_errors.sql")
for n in sorted(named - scope):
    bad.append(f"  {n}: in the change-path matrix but not a scope setting")
# 4. No role-granting hook.
if re.search(r"\bcheck_security_locked_guc\b", guc) or re.search(r"is_member_of_role\s*\(", guc):
    bad.append("  plexaridb_guc.c: a check hook that grants by role")

if bad:
    print("check-scope-settings:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-scope-settings: {len(scope)} scope settings, each PGC_SUSET with "
      f"GUC_NO_RESET_ALL, read by pdb_engine_scope_set and in the matrix")
PY
