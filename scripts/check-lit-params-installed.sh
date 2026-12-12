#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-lit-params-installed.sh — every entry point executes a plan with
# the statement's parameters installed for the SQL emitters, through one
# installer, and a reserved literal name with no value is refused.
#
# THE CLASS
#
# Literal normalization plans `a.k = 7` as `a.k = $_pdb_lit_0`; the
# planner pushes the comparison into the scan's SQL and strips it from
# the Filter, and the SQL emitters read the value from a process global
# (cypher_current_lit_params), not from the execution context.  An entry
# point that sets that global by hand can get it wrong in several ways:
# put the values into its context and never into the global, so a scan
# planned for the same text reads every node of the label and a SET
# behind the literal writes all of them; drop a CALL's implicit
# arguments; clear the outer statement's values on its way out when it
# runs from inside another statement's SQL; or leave its freed values
# installed when it fails.  An emitter that finds no value and writes no
# condition widens the scan for a stripped predicate instead of failing.
#
# WHAT IT FLAGS
#
# - a write to cypher_current_lit_params[_null] anywhere under src/ but
#   cypher_exec_statement (cypher_exec.c), which installs the values from
#   ctx->params and restores what was there in a PG_FINALLY;
# - a call of cypher_exec_plan, or a declaration of it, outside the
#   executor's own files (src/query/cypher/cypher_exec*.c and
#   cypher_expr.c, whose calls run a plan's children inside an execution
#   already installed): an entry point executes through
#   cypher_exec_statement;
# - one of the known entry points (pdb_cypher_guts,
#   pdb_cypher_profile_guts) not calling cypher_exec_statement;
# - resolve_param_value not raising for a PDB_LIT_PARAM_PREFIX name with
#   no value.
#
# Exit 0 when clean, 1 with the offending lines otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os, re, sys

def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)

def functions(text):
    """(name, body_start, body_end) for every top-level function definition."""
    out = []
    for m in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)\(", text, re.M):
        brace = text.find("{", m.end())
        semi = text.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue
        depth = 0
        for j in range(brace, len(text)):
            if text[j] == "{":
                depth += 1
            elif text[j] == "}":
                depth -= 1
                if depth == 0:
                    out.append((m.group(1), brace, j + 1))
                    break
    return out

def owner(funcs, pos):
    for name, s, e in funcs:
        if s <= pos < e:
            return name
    return None

def line_of(text, pos):
    return text.count("\n", 0, pos) + 1

EXEC = "src/query/cypher/cypher_exec.c"
HELPERS = "src/query/cypher/cypher_exec_helpers.c"
executor = re.compile(r"src/query/cypher/(cypher_exec[a-z_]*|cypher_expr)\.c$")
entry_points = {
    "src/query/cypher/cypher_query.c": ["pdb_cypher_guts",
                                        "pdb_cypher_profile_guts"],
}

bad = []
sources = {}
for root, _, files in os.walk("src"):
    for f in files:
        if f.endswith(".c"):
            path = os.path.join(root, f)
            sources[path] = strip_comments(
                open(path, encoding="utf-8", errors="replace").read())

# Writes to the global: only the installer.
write = re.compile(r"\bcypher_current_lit_params(_null)?\s*=(?!=)")
for path, text in sources.items():
    funcs = functions(text)
    for m in write.finditer(text):
        who = owner(funcs, m.start())
        if who is None and path == EXEC:
            continue            # the file-scope definition
        if path == EXEC and who == "cypher_exec_statement":
            continue
        bad.append(f"{path}:{line_of(text, m.start())}: cypher_current_lit_params "
                   f"written in {who or 'file scope'}; only "
                   f"cypher_exec_statement installs the values")

ex = sources.get(EXEC, "")
body = None
for name, s, e in functions(ex):
    if name == "cypher_exec_statement":
        body = ex[s:e]
if body is None:
    bad.append(f"{EXEC}: cypher_exec_statement not found")
else:
    if not re.search(r"cypher_current_lit_params\s*=[^;]*ctx->params\b", body) \
            or not re.search(r"cypher_current_lit_params_null\s*=\s*ctx->params_null",
                             body):
        bad.append(f"{EXEC}: cypher_exec_statement does not install the values "
                   f"from ctx->params / ctx->params_null")
    if not re.search(r"PG_TRY\(\).*cypher_exec_plan\(.*PG_FINALLY\(\).*"
                     r"cypher_current_lit_params\s*=\s*saved\b.*"
                     r"cypher_current_lit_params_null\s*=\s*saved_null\b",
                     body, re.S):
        bad.append(f"{EXEC}: cypher_exec_statement does not run the plan in a "
                   f"PG_TRY and restore the saved values in its PG_FINALLY")

# cypher_exec_plan: the executor's own files only.
call = re.compile(r"\bcypher_exec_plan\s*\(")
for path, text in sources.items():
    if executor.search(path):
        continue
    for m in call.finditer(text):
        bad.append(f"{path}:{line_of(text, m.start())}: cypher_exec_plan "
                   f"called or declared outside the executor; execute "
                   f"through cypher_exec_statement")

# The known entry points install through it.
for path, names in entry_points.items():
    text = sources.get(path)
    if text is None:
        bad.append(f"{path}: not found")
        continue
    funcs = {n: (s, e) for n, s, e in functions(text)}
    for name in names:
        if name not in funcs:
            bad.append(f"{path}: entry point {name} not found")
        elif "cypher_exec_statement(" not in text[funcs[name][0]:funcs[name][1]]:
            bad.append(f"{path}: entry point {name} does not execute through "
                       f"cypher_exec_statement")

# The emitters' resolver refuses a reserved name with no value.
hp = sources.get(HELPERS, "")
rp = None
for name, s, e in functions(hp):
    if name == "resolve_param_value":
        rp = hp[s:e]
if rp is None:
    bad.append(f"{HELPERS}: resolve_param_value not found")
elif not re.search(r"strncmp\([^;]*PDB_LIT_PARAM_PREFIX[^;]*\)\s*==\s*0\s*\)?\s*"
                   r"ereport\(\s*ERROR", rp):
    bad.append(f"{HELPERS}: resolve_param_value does not raise for a "
               f"PDB_LIT_PARAM_PREFIX name with no value (declining drops a "
               f"predicate the planner stripped from the Filter)")

if bad:
    print("check-lit-params-installed: an entry point may execute a plan "
          "without its literal values:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-lit-params-installed: OK (every entry point executes through "
      "cypher_exec_statement; a reserved name with no value raises)")
PY
