#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-function-policy.sh -- every path from a Cypher expression into the
# extension's SQL goes through the function policy.
#
# THE CLASS
#
# plexaridb.allowed_operations classifies plan nodes, and a function call in
# an expression is not a plan node.  Without a policy on calls, a session
# limited to 'read' could create a node with `RETURN apoc.create.node(...)`,
# run SQL text through apoc.periodic.iterate, or inline SQL that calls a
# writer through a pdb_sql() marker.  The bridge from a Cypher call to a
# SQL function must also not paste the function name, which can be any
# token the parser accepts, into SQL unquoted.
#
# THE PATHS (and what holds each)
#
#   the APOC bridge (cypher_call_func)
#       the name is checked to be an identifier (fn_bridge_name), the call
#       is resolved in the extension's schema (fn_bridge_resolve), the
#       policy runs on every function it resolves to (fn_policy_check)
#       before the rendering loop and outside its error handling, and the
#       SQL names the schema and the function quoted;
#   a user function's body (cypher_call_udf)
#       evaluated by cypher_eval_expr: its calls reach the bridge;
#   the SQL-text functions (apoc.periodic.*, apoc.do.*)
#       bridged, and classified by the policy as every write;
#   nested Cypher (apoc.cypher.*, apoc.case)
#       runs through pdb_cypher, whose statement is checked;
#   pdb_sql(...) text
#       every site that inlines it takes it from cypher_raw_sql_text and
#       places it in a "(%s)" slot; cypher_raw_sql_text hands it to
#       cypher_sql_text_checked (cypher_sql_text.c), which holds it to one
#       SELECT, returns it with the newline that ends a trailing comment,
#       and in a restricted session (allowed_operations is one of its
#       settings) analyses, rewrites and classifies it: no VOLATILE or
#       unreviewed function, aggregate support function or domain
#       coercion, no catalog, and an extension's relations only under row
#       security.
#
# A procedure CALL is a clause, a plan node allowed_operations classifies;
# it is no expression path.
#
# WHAT IT FLAGS
#
# (comments are stripped first)
# - cypher_call_func's bridge, before its first PG_TRY: no refusal of a name
#   fn_bridge_name rejects, no fn_policy_check on each function
#   fn_bridge_resolve resolves, or a disabled branch (if (0), #if 0); its
#   rendering loop running a mode that resolved nothing, not casting each
#   argument to the type it resolved to, or building the SQL without
#   quote_identifier on the schema and the name;
# - resolve_pdb_sql_param called outside cypher_raw_sql_text;
# - a plan's id_subquery_sql or dst_id_subquery_sql text used other than
#   tested (== or != NULL, !, a || or && operand, a ternary's test, a
#   condition's last operand), assigned, or passed to cypher_raw_sql_text;
# - a "pdb_sql" marker an executor function handles without
#   cypher_raw_sql_text after it, or whose literal it reads other than to
#   test it or pass it to the guard;
# - a cypher_raw_sql_text text an appendStringInfo* places other than in a
#   "(%s)" slot;
# - cypher_raw_sql_text returning a text cypher_sql_text_checked did not
#   check, or cypher_sql_text_checked, check_query, check_walker,
#   classify_function or check_relation without the step named above.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys


def functions(path):
    src = open(path).read()
    out = []
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\s*\(", src, re.M):
        brace = src.find("\n{", m.end())
        semi = src.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue
        i, depth = brace + 2, 1
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        out.append((m.group(1), src.count("\n", 0, m.start()) + 1, src[m.start():i]))
    return out


def strip_comments(code):
    code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), code, flags=re.S)
    return re.sub(r"//[^\n]*", "", code)


bad = []
FUNC = "src/query/cypher/cypher_func.c"
body = next((b for n, _, b in functions(FUNC) if n == "cypher_call_func"), None)
if body is None:
    bad.append(f"{FUNC}: cypher_call_func not found")
else:
    code = strip_comments(body)
    a = code.find('strncmp(lower, "apoc.", 5)')
    t = code.find("PG_TRY", a)
    if a < 0 or t < 0:
        bad.append(f"{FUNC}: the APOC bridge or its PG_TRY not found in cypher_call_func")
    else:
        head = code[a:t]
        if re.search(r"#\s*if\s+0|\bif\s*\(\s*(0|false)\s*\)", head):
            bad.append(f"{FUNC}: the bridge's head holds a disabled branch")
        if not re.search(r"!\s*fn_bridge_name\([^;]*\)\s*\)\s*ereport\(\s*ERROR", head, re.S):
            bad.append(f"{FUNC}: the bridge does not refuse a name fn_bridge_name rejects "
                       "before its PG_TRY")
        if not re.search(r"mode_fn\[mode\]\s*=\s*fn_bridge_resolve\(.{0,400}?"
                         r"fn_policy_check\(\s*mode_fn\[mode\]", head, re.S):
            bad.append(f"{FUNC}: the bridge does not run fn_policy_check on each function "
                       "fn_bridge_resolve resolves, before its PG_TRY")
        if not re.search(r"if\s*\(\s*!\s*OidIsValid\(\s*mode_fn\[mode\]\s*\)\s*\)\s*continue", code[a:]):
            bad.append(f"{FUNC}: the bridge's rendering loop runs a mode that resolved nothing")
        if "format_type_be(mode_types[mode][ai])" not in code[a:]:
            bad.append(f"{FUNC}: the bridge does not cast each argument to the type it resolved to")
        if not re.search(r"quote_identifier\(nspname\),\s*quote_identifier\(fn_sql\)", code[a:]):
            bad.append(f"{FUNC}: the bridge's SQL does not quote the schema and the function name")
        if re.search(r'"SELECT to_jsonb\(%s\(",\s*fn_sql', code):
            bad.append(f"{FUNC}: the bridge interpolates the function name unquoted")

# How a plan's pdb_sql text field may be used outside the guard: tested
# (== / != NULL, !, a || or && operand, a ternary's test, a condition's
# last operand), assigned, or passed to cypher_raw_sql_text.
FIELD = re.compile(r"->(dst_id_subquery_sql|id_subquery_sql)\b(?!_)")


def field_use_ok(code, m):
    before = code[max(0, m.start() - 200):m.start()]
    after = code[m.end():m.end() + 16]
    # the expression the field ends: strip the object it hangs off
    lead = re.sub(r"[A-Za-z_][A-Za-z0-9_]*(\s*(->|\.)\s*[A-Za-z_][A-Za-z0-9_]*)*\s*$", "", before)
    if re.search(r"cypher_raw_sql_text\(\s*$", lead):
        return True
    if re.match(r"\s*(==|!=|\|\||&&|\?)", after):
        return True
    if re.search(r"!\s*$", lead):
        return True
    if re.match(r"\s*=[^=]", after):
        return True
    if re.match(r"\s*\)", after) and re.search(r"(\bif|\bwhile)\s*\(\s*$|(\|\||&&)\s*$", lead):
        return True
    return False


for path in sorted(glob.glob("src/query/cypher/*.c")):
    for name, line, b in functions(path):
        code = strip_comments(b)
        if "resolve_pdb_sql_param(" in code and name not in ("cypher_raw_sql_text",
                                                             "resolve_pdb_sql_param"):
            bad.append(f"{path}:{line}: {name} resolves pdb_sql text without cypher_raw_sql_text")
        if not path.endswith("cypher_planner.c"):
            for m in FIELD.finditer(code):
                if not field_use_ok(code, m):
                    bad.append(f"{path}:{line + code.count(chr(10), 0, m.start())}: {name} reads "
                               f"{m.group(1)} text without cypher_raw_sql_text")
        if path.endswith(("cypher_planner.c", "cypher_func.c")):
            continue
        # Each pdb_sql marker an executor function handles takes the call's
        # text through the guard, and reads the literal only to test it or
        # to pass it to the guard.
        for mm in re.finditer(r'"pdb_sql"', code):
            at = mm.start()
            # the block the marker's test opens
            open_at = code.find("{", at)
            i, depth = open_at + 1, 1
            while 0 < open_at and i < len(code) and depth:
                depth += {"{": 1, "}": -1}.get(code[i], 0)
                i += 1
            window = code[at:i] if open_at > 0 else code[at:]
            ln = line + code.count("\n", 0, at)
            if "cypher_raw_sql_text(" not in window:
                bad.append(f"{path}:{ln}: {name} handles a pdb_sql marker without cypher_raw_sql_text")
                continue
            for vm in re.finditer(r"\b\w+->value\b", window):
                pre = window[max(0, vm.start() - 40):vm.start()]
                post = window[vm.end():vm.end() + 6]
                if re.search(r"cypher_raw_sql_text\(\s*$", pre) or re.match(r"\s*(&&|\[0\])", post):
                    continue
                bad.append(f"{path}:{ln}: {name} reads a pdb_sql literal other than through "
                           "cypher_raw_sql_text")

# Where a site places the text: the conversion its argument fills must be
# a "%s" directly inside parentheses (a newline may precede the ")").
def call_args(code, start):
    """The top-level arguments of the call whose "(" is at start."""
    args, depth, i, cur = [], 0, start + 1, ""
    while i < len(code):
        ch = code[i]
        if ch in "\"'":
            j = i + 1
            while j < len(code) and code[j] != ch:
                j += 2 if code[j] == "\\" else 1
            cur += code[i:j + 1]
            i = j + 1
            continue
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            if depth == 0:
                args.append(cur.strip())
                return args
            depth -= 1
        elif ch == "," and depth == 0:
            args.append(cur.strip())
            cur = ""
            i += 1
            continue
        cur += ch
        i += 1
    return args


CONV = re.compile(r"%(%|[-+ #0]*\d*(?:\.\d+)?(?:hh|h|ll|l|z|j|t)?[diouxXeEfgGcsp])")
for path in sorted(glob.glob("src/query/cypher/*.c")):
    for name, line, b in functions(path):
        code = strip_comments(b)
        if "cypher_raw_sql_text(" not in code or name == "cypher_raw_sql_text":
            continue
        texts = set(re.findall(r"(\w+)\s*=\s*cypher_raw_sql_text\s*\(", code))
        for m in re.finditer(r"\bappendStringInfo\w*\s*\(", code):
            args = call_args(code, m.end() - 1)
            if len(args) < 3:
                continue
            fmt = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', args[1]))
            convs = [c for c in CONV.finditer(fmt) if c.group(1) != "%"]
            for k, a in enumerate(args[2:]):
                if not ("cypher_raw_sql_text(" in a or a in texts):
                    continue
                ln = line + code.count("\n", 0, m.start())
                if k >= len(convs):
                    bad.append(f"{path}:{ln}: {name} passes pdb_sql text no conversion takes")
                    continue
                c = convs[k]
                if not (c.group(0) == "%s" and fmt[:c.start()].endswith("(") and
                        re.match(r"(\\n)?\)", fmt[c.end():])):
                    bad.append(f"{path}:{ln}: {name} places pdb_sql text outside a \"(%s)\" slot")

# The check itself (cypher_sql_text.c).
CHK = "src/query/cypher/cypher_sql_text.c"
chk_fns = {n: strip_comments(b) for n, _, b in functions(CHK)}
help_fns = {n: strip_comments(b) for n, _, b in functions("src/query/cypher/cypher_exec_helpers.c")}
if not re.search(r"return\s+cypher_sql_text_checked\s*\(", help_fns.get("cypher_raw_sql_text", "")):
    bad.append("src/query/cypher/cypher_exec_helpers.c: cypher_raw_sql_text returns a text "
               "cypher_sql_text_checked did not check")
STEPS = {
    "cypher_sql_text_checked": [
        ("raw_parser(", "parses the text"),
        ("list_length(raw) != 1", "refuses more than one statement"),
        ("rs->stmt_location != 0 || rs->stmt_len != 0", "refuses a semicolon"),
        ("IsA(rs->stmt, SelectStmt)", "refuses anything but a SELECT"),
        ("intoClause", "refuses SELECT INTO"),
        ("raw_walker(", "walks the text before analysis"),
        ("transformTopLevelStmt(", "analyses a restricted session's text"),
        ("unqualified_walker(", "refuses a relation named without its schema"),
        ("QueryRewrite(", "rewrites it"),
        ("check_query(", "classifies it"),
    ],
    "check_query": [
        ("CMD_SELECT", "refuses a statement other than a SELECT"),
        ("rowMarks", "refuses FOR UPDATE / FOR SHARE"),
        ("hasModifyingCTE", "refuses a data-modifying WITH"),
        ("check_relation(", "checks the range table's relations"),
        ("QTW_EXAMINE_RTES_BEFORE", "walks the range table"),
    ],
    "check_walker": [
        ("check_functions_in_node(", "classifies the functions a node calls"),
        ("classify_aggregate(", "classifies aggregate support functions"),
        ("CoerceToDomain", "refuses a domain coercion"),
        ("SQLValueFunction", "refuses the session's identity"),
        ("type_admitted(", "checks each expression's type"),
        ("check_rte(", "checks each range table entry"),
    ],
    "classify_function": [
        ("PROVOLATILE_VOLATILE", "refuses a VOLATILE function"),
        ("of_reviewed_extension(", "admits only reviewed extensions' functions"),
        ("cypher_fn_policy_required_ops(", "holds PlexariDB's functions to the function policy"),
        ("prosecdef", "refuses SECURITY DEFINER"),
        ("proparallel", "refuses a function not parallel safe"),
        ("stable_reviewed", "admits STABLE built-ins by reviewed name only"),
    ],
    "check_relation": [
        ("RELKIND_RELATION", "admits only tables, partitions and materialized views"),
        ("PG_CATALOG_NAMESPACE", "refuses the system catalogs"),
        ("check_enable_rls(", "admits an extension's relation only under row security"),
        ("RLS_ENABLED", "admits an extension's relation only under row security"),
    ],
}
for fn, steps in STEPS.items():
    body = chk_fns.get(fn)
    if body is None:
        bad.append(f"{CHK}: {fn} is gone; update this check")
        continue
    for token, what in steps:
        if token not in body:
            bad.append(f"{CHK}: {fn} no longer {what}")
returns = re.findall(r"\breturn\b[^;]*;", chk_fns.get("cypher_sql_text_checked", ""))
if returns != ['return psprintf("%s\\n", text);']:
    bad.append(f"{CHK}: cypher_sql_text_checked must return the text and a newline, and only that "
               "(a trailing line comment would swallow the engine's closing parenthesis)")

if bad:
    print("check-function-policy: an expression reaches the extension's SQL around the function policy:")
    print("\n".join("  " + b for b in bad))
    print("Route the call through the bridge's policy (cypher_func.c) or pdb_sql text through")
    print("cypher_raw_sql_text (cypher_exec_helpers.c).")
    sys.exit(1)
print("check-function-policy: the bridge resolves, checks and quotes every call; every pdb_sql "
      "inlining goes through cypher_raw_sql_text")
PY
