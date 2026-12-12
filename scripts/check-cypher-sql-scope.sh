#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-cypher-sql-scope.sh -- under an engine scope, Cypher reaches only
# the SQL the scope can hold.
#
# THE CLASS
#
# The engine scope (plexaridb.tenant_id, allowed_labels, allowed_edge_types,
# the access-control-list (ACL) predicates) is rendered by the engine's own
# clauses.  Cypher also runs SQL functions by name: a procedure CALL builds
# `SELECT * FROM <name>(...)`, the APOC bridge runs apoc_* functions, and
# pdb_sql() inlines SQL text.  None of that SQL carries the scope's
# clauses.  Left open, under tenant_id = 'ta' apoc.node.degree counts
# another tenant's relationships, CALL pdb_node_key reads another
# tenant's property by id, CALL ts_stat or query_to_xml runs SQL text over
# every row, and the algorithm procedures read the whole graph.
#
# THE RULE
#
# In a restricted session (pdb_session_restricted: any scope input, row
# security confining the role, or a switched identity -- the predicate is
# check-restricted-session.sh's) a CALL and the bridge admit only an
# explicit list (cypher_func.c): nested Cypher, which re-checks its
# statement, and pure apoc functions; the six graph readers people use most
# (apoc.node.degree / degree.in / degree.out, apoc.rel.startNode / endNode,
# apoc.node.labels) are answered inline under the scope.  This check holds:
#
# 1. the list: both arrays sorted and unique (bsearch); every pure entry
#    defined by the extension's SQL (sql/extension/0*.sql,
#    sql/modules/**/*.sql), every definition IMMUTABLE and not SECURITY
#    DEFINER, and its body -- and every body it calls that the SQL defines,
#    transitively -- runs no EXECUTE or SQL-text built-in, writes nothing,
#    and names no relation; a C entry is on the reviewed list and its file
#    runs no SPI and opens no relation.  Every nested entry reaches
#    pdb_cypher (a SQL one) or is one of the reviewed C entry points, and
#    runs no EXECUTE on the way;
# 2. every CALL site: each `SELECT * FROM %s(` takes its name from
#    call_function_sql, which qualifies the name with the extension's schema
#    under a restricted setting (a scope, or allowed_operations without
#    every write) and calls the gate; no other CALL code looks a procedure
#    up by name; the user-procedure branch reads nothing in a restricted
#    session; the count pushdown declines in one;
# 3. the bridge: cypher_scope_admit_function beside every fn_policy_check
#    (its own call: the policy returns early while allowed_operations is
#    unset), and func_apoc_scoped ahead of the user-function lookup and the
#    bridge, scoping through cypher_scope_clause;
# 4. pdb_sql: cypher_raw_sql_text hands every text to cypher_sql_text_checked,
#    under the restricted session's policy when pdb_session_restricted();
# 5. the SQL-text runners' C entries (apoc_do.c, apoc_periodic.c) and the
#    two jsonb checks refuse at entry, before any SPI.
#
# KNOWN LIMITS: a callee named in dynamic SQL text is not followed (EXECUTE
# fails rule 1); a relation reached through a view or a function the SQL
# does not define is judged by name only.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys

bad = []


def strip_c(src):
    """Blank C comments, keeping line numbers and string literals."""
    out, i, n = [], 0, len(src)
    while i < n:
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif src[i] == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == "\\" else 1
            out.append(src[i:j + 1])
            i = j + 1
        else:
            out.append(src[i])
            i += 1
    return "".join(out)


def functions(src):
    """name -> body text of each function defined with its name at column 0."""
    out = {}
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\s*\(", src, re.M):
        brace = src.find("\n{", m.end())
        semi = src.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue
        i, depth = brace + 2, 1
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        out[m.group(1)] = src[brace:i]
    return out


def need(cond, msg):
    if not cond:
        bad.append(msg)


FUNC = "src/query/cypher/cypher_func.c"
EXEC = "src/query/cypher/cypher_exec.c"
HELP = "src/query/cypher/cypher_exec_helpers.c"
EXPR = "src/query/cypher/cypher_expr.c"
func_src = strip_c(open(FUNC).read())
exec_src = strip_c(open(EXEC).read())
ff = functions(func_src)
ef = functions(exec_src)

# ---- 1. the list -----------------------------------------------------------
def array(name):
    m = re.search(r"\b" + name + r"\[\]\s*=\s*\{(.*?)\};", func_src, re.S)
    return re.findall(r'"([a-z0-9_]+)"', m.group(1)) if m else None


nested = array("scope_nested_cypher")
pure = array("scope_pure_apoc")
if nested is None or pure is None:
    print("check-cypher-sql-scope: scope_nested_cypher / scope_pure_apoc not found in " + FUNC)
    sys.exit(1)
for label, lst in (("scope_nested_cypher", nested), ("scope_pure_apoc", pure)):
    need(lst == sorted(lst) and len(set(lst)) == len(lst),
         f"{FUNC}: {label} must be sorted and unique (the gate bsearches it)")

files = sorted(glob.glob("sql/extension/0*.sql")) + \
    sorted(glob.glob("sql/modules/**/*.sql", recursive=True))
HEAD = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?"
                  r"(\"?[A-Za-z_][A-Za-z0-9_]*\"?)\s*\(", re.I)
RELDEF = re.compile(r"CREATE\s+(?:UNLOGGED\s+|TEMP(?:ORARY)?\s+)?(?:OR\s+REPLACE\s+)?"
                    r"(?:MATERIALIZED\s+)?(?:TABLE|VIEW)\s+(?:IF\s+NOT\s+EXISTS\s+)?"
                    r"(?:plexaridb\.)?\"?([A-Za-z_][A-Za-z0-9_]*)", re.I)
defs = {}
relations = set()


def statement_end(text, start):
    """The end of the CREATE FUNCTION statement at start, and its body."""
    i, n = start, len(text)
    body = ""
    while i < n:
        c = text[i]
        if text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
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
            tag = m.group(0)
            j = text.find(tag, i + len(tag))
            if j < 0:
                return n, body
            body += text[i + len(tag):j]
            i = j + len(tag)
            continue
        if c == ";":
            return i, body
        i += 1
    return n, body


for f in files:
    text = open(f).read()
    relations.update(m.group(1).lower() for m in RELDEF.finditer(text))
    for m in HEAD.finditer(text):
        end, body = statement_end(text, m.end())
        stmt = text[m.start():end]
        bare = stmt.replace(body, " ") if body else stmt
        name = m.group(1).strip('"').lower()
        vol = re.search(r"\b(IMMUTABLE|STABLE|VOLATILE)\b", bare, re.I)
        lang = re.search(r"\bLANGUAGE\s+'?(\w+)'?", bare, re.I)
        # String literals blanked: a call or a relation named inside one is
        # text, and a ';' in a RAISE message hides nothing.
        code = re.sub(r"--[^\n]*", " ", body)
        code = re.sub(r"'(?:[^']|'')*'", "''", code)
        defs.setdefault(name, []).append({
            "where": f"{f}:{text.count(chr(10), 0, m.start()) + 1}",
            "vol": (vol.group(1).upper() if vol else "VOLATILE"),
            "lang": (lang.group(1).lower() if lang else "sql"),
            "secdef": bool(re.search(r"\bSECURITY\s+DEFINER\b", bare, re.I)),
            "body": code,
        })

# C functions on the list, reviewed: each computes on its arguments.
C_PURE_REVIEWED = {
    "apoc_coll_flatten": "src/engine/algorithms/apoc/apoc_coll.c",
    "apoc_map_fromlists": "src/engine/algorithms/apoc/apoc_map.c",
    "apoc_map_frompairs": "src/engine/algorithms/apoc/apoc_map.c",
    "pdb_engine_key": "src/engine/storage/engine_keys.c",
    "_pdb_float_jsonb": "src/query/cypher/cypher_float_jsonb.c",
}
# The C entry points that run their text as Cypher under the session's
# settings.
C_NESTED = {"pdb_cypher", "pdb_graph_table"}
CALL = re.compile(r"\b([a-z_][a-z0-9_]*)\s*\(", re.I)
# SQL text, writes, files and settings a function may not reach and stay
# pure: dynamic SQL, the built-ins that run a query given as text, and the
# writers PostgreSQL lets a non-volatile function call.
IMPURE = re.compile(
    r"\bEXECUTE\b|\b(?:query_to_xml\w*|table_to_xml\w*|cursor_to_xml\w*|"
    r"database_to_xml\w*|schema_to_xml\w*|ts_stat|xpath_table|dblink\w*|"
    r"pg_read_file|pg_read_binary_file|pg_ls_dir|pg_stat_file|lo_\w+|"
    r"nextval|setval|set_config|current_setting|pg_notify)\s*\(", re.I)
RELREF = re.compile(r"\b(?:FROM|JOIN|INTO|UPDATE|TABLE)\s+(?:ONLY\s+)?"
                    r"(?:([a-z_][a-z0-9_]*)\.)?([a-z_][a-z0-9_]*)\b(?!\s*\()", re.I)
c_files = {}


def c_file_clean(path):
    if path not in c_files:
        src = strip_c(open(path).read())
        c_files[path] = not re.search(
            r"\bSPI_\w+\s*\(|\b(?:table_open|relation_open|heap_open|index_open|"
            r"systable_beginscan)\s*\(", src)
    return c_files[path]


def purity(name, path, seen):
    """Why `name` is not pure, or None."""
    if name in seen:
        return None
    seen.add(name)
    if name not in defs:
        return " -> ".join(path) + " is not defined by the extension's SQL"
    for d in defs[name]:
        if d["vol"] != "IMMUTABLE":
            return " -> ".join(path) + f" is {d['vol']} ({d['where']})"
        if d["secdef"]:
            return " -> ".join(path) + f" is SECURITY DEFINER ({d['where']})"
        if d["lang"] == "c":
            src = C_PURE_REVIEWED.get(name)
            if src is None:
                return " -> ".join(path) + f" is a C function not on the reviewed list ({d['where']})"
            if not c_file_clean(src):
                return " -> ".join(path) + f": {src} runs SPI or opens a relation"
            continue
        if d["lang"] not in ("sql", "plpgsql"):
            return " -> ".join(path) + f" is LANGUAGE {d['lang']} ({d['where']})"
        m = IMPURE.search(d["body"])
        if m:
            return " -> ".join(path) + f" runs {m.group(0).strip()} ({d['where']})"
        for r in RELREF.finditer(d["body"]):
            schema, rel = (r.group(1) or "").lower(), r.group(2).lower()
            if rel in relations or schema in ("pg_catalog", "information_schema", "plexaridb") \
                    or rel.startswith("pg_"):
                return " -> ".join(path) + f" names the relation {rel} ({d['where']})"
        for callee in sorted(set(c.lower() for c in CALL.findall(d["body"]))):
            if callee in defs and callee != name:
                why = purity(callee, path + [callee], seen)
                if why:
                    return why
    return None


for name in pure:
    why = purity(name, [name], set())
    if why:
        bad.append(f"{FUNC}: scope_pure_apoc lists {name}, which is not pure: {why}")


def reaches_cypher(name, seen):
    if name == "pdb_cypher":
        return True
    if name in seen or name not in defs:
        return False
    seen.add(name)
    for d in defs[name]:
        if d["lang"] == "c":
            continue
        for callee in sorted(set(c.lower() for c in CALL.findall(d["body"]))):
            if callee in defs and reaches_cypher(callee, seen):
                return True
    return False


for name in nested:
    if name not in defs:
        bad.append(f"{FUNC}: scope_nested_cypher lists {name}, which the extension's SQL does not define")
        continue
    for d in defs[name]:
        if d["lang"] == "c":
            need(name in C_NESTED, f"{d['where']}: {name} is C and not a reviewed Cypher entry point")
            continue
        m = IMPURE.search(d["body"])
        need(m is None or m.group(0).strip().upper() != "EXECUTE",
             f"{d['where']}: nested-Cypher entry {name} runs EXECUTE")
    need(name in C_NESTED or reaches_cypher(name, set()),
         f"{FUNC}: scope_nested_cypher lists {name}, whose body does not reach pdb_cypher")

# ---- 2. every CALL site ----------------------------------------------------
cfs = ef.get("call_function_sql")
need(cfs is not None, f"{EXEC}: call_function_sql is gone; every CALL names its function through it")
if cfs:
    for token in ("pdb_session_restricted", "cypher_allowed_operations", "CYP_PLAN_OP_EVERY_WRITE",
                  "pdb_extension_namespace", "cypher_scope_admit_call", "get_namespace_name"):
        need(token in cfs, f"{EXEC}: call_function_sql no longer uses {token}: the name must be "
             "qualified with the extension's schema under a restricted setting and gated under a scope")
    # a CALL's gate: the CALL-only readers, else the bridge's own gate
    adm = functions(strip_c(open(FUNC).read())).get("cypher_scope_admit_call", "")
    need(re.search(r"\bcypher_scope_admit_function\s*\(", adm) is not None,
         f"{FUNC}: cypher_scope_admit_call does not fall back to cypher_scope_admit_function")
for path in sorted(glob.glob("src/query/**/*.c", recursive=True)):
    src = strip_c(open(path).read())
    fns = functions(src)
    for fname, body in fns.items():
        for m in re.finditer(r'appendStringInfo\(\s*&?\s*\w+\s*,\s*"[^"]*FROM %s\("\s*,\s*([^;]*?)\)\s*;', body):
            arg = m.group(1).strip()
            need(arg == "fn_sql" and re.search(r"\bfn_sql\s*=\s*call_function_sql\s*\(", body),
                 f"{path}: {fname} builds `SELECT * FROM %s(` from {arg}; take the name from "
                 "call_function_sql (fn_sql), which qualifies and gates it")
        if fname != "call_function_sql" and "procedure_name" in body and \
                re.search(r"SearchSysCacheList1\s*\(\s*PROCNAMEARGSNSP", body):
            bad.append(f"{path}: {fname} looks a procedure up by name itself; call_function_sql is "
                       "the one lookup (it answers per setting)")
        if re.search(r"quote_identifier\s*\(\s*\w+->procedure_name\s*\)", body):
            bad.append(f"{path}: {fname} quotes a procedure name for SQL itself; take it from "
                       "call_function_sql")
call_body = ef.get("exec_call", "")
lookups = [m.start() for m in re.finditer(r"\bSPI_execute_plan\s*\(\s*user_proc_plan\b", call_body)]
guards = [m.end() for m in re.finditer(r"if\s*\(\s*!\s*pdb_session_restricted\s*\(\s*\)\s*\)\s*\{", call_body)]
need(lookups and all(any(0 < l - g < 300 for g in guards) for l in lookups),
     f"{EXEC}: exec_call's user-procedure lookup must run only outside a restricted session "
     "(its rows are stored with the declaration, outside the scope, and the catalog is not "
     "the tenant's to read)")
push = ef.get("try_count_call_pushdown", "")
gate = re.search(r"if\s*\(\s*pdb_session_restricted\s*\(\s*\)\s*\)\s*return\s+NULL\s*;", push)
spi = re.search(r"\bSPI_execute\s*\(", push)
need(gate and spi and gate.start() < spi.start(),
     f"{EXEC}: try_count_call_pushdown must decline in a restricted session before it runs anything")

# ---- 3. the bridge -----------------------------------------------------------
ccf = ff.get("cypher_call_func", "")
policies = [m.start() for m in re.finditer(r"\bfn_policy_check\s*\(\s*mode_fn\[", ccf)]
admits = [m.start() for m in re.finditer(
    r"\bcypher_scope_admit_function\s*\(\s*fn_sql\s*,\s*mode_fn\[\s*mode\s*\]", ccf)]
need(policies and len(policies) == len(admits) and
     all(0 < a - p < 600 for p, a in zip(policies, admits)),
     f"{FUNC}: cypher_call_func must call cypher_scope_admit_function(fn_sql, mode_fn[mode], ...) "
     "beside every fn_policy_check on a resolved function")
scoped_at = ccf.find("func_apoc_scoped(")
udf_at = ccf.find("cypher_call_udf(")
bridge_at = ccf.find('strncmp(lower, "apoc.", 5)')
need(0 <= scoped_at < udf_at and scoped_at < bridge_at,
     f"{FUNC}: func_apoc_scoped must run ahead of the user-function lookup and the bridge")
fas = ff.get("func_apoc_scoped", "")
for token in ("func_scope_context", "cypher_scope_clause",
              '"apoc.node.degree"', '"apoc.node.degree.in"', '"apoc.node.degree.out"',
              '"apoc.rel.startnode"', '"apoc.rel.endnode"', '"apoc.node.labels"'):
    need(token in fas, f"{FUNC}: func_apoc_scoped no longer has {token}")
adm = ff.get("cypher_scope_admit_function", "")
for token in ("pdb_session_restricted", "scope_nested_cypher", "scope_pure_apoc", "scope_fn_pure"):
    need(token in adm, f"{FUNC}: cypher_scope_admit_function no longer uses {token}")
fnp = ff.get("scope_proc_pure", "")
for token in ("PROVOLATILE_IMMUTABLE", "prosecdef", "pronamespace"):
    need(token in fnp, f"{FUNC}: scope_proc_pure no longer checks {token}")

# ---- 4. pdb_sql --------------------------------------------------------------
helpers = functions(strip_c(open(HELP).read()))
raw_text = helpers.get("cypher_raw_sql_text", "")
need(re.search(r"cypher_sql_text_checked\s*\(", raw_text) and
     re.search(r"pdb_session_restricted\s*\(\s*\)\s*\?\s*CYPHER_SQL_TEXT_SCOPED", raw_text),
     f"{HELP}: cypher_raw_sql_text must check every text, under the restricted session's "
     f"policy when pdb_session_restricted() (cypher_sql_text_checked)")
need("pdb_session_restricted" in ef.get("pdb_refuse_sql_text_under_scope", ""),
     f"{EXEC}: pdb_refuse_sql_text_under_scope must test pdb_session_restricted")
need(re.search(r"pdb_cypher_scope_in_force\s*\|\|\s*cypher_exec_scope_settings_set\s*\(\s*\)",
               ef.get("pdb_engine_scope_set", "")),
     f"{EXEC}: pdb_engine_scope_set must answer for the statement's scope and the session's settings")

# ---- 5. the SQL-text runners and the jsonb checks -------------------------------
for path in ("src/engine/algorithms/apoc/apoc_do.c", "src/engine/algorithms/apoc/apoc_periodic.c"):
    src = strip_c(open(path).read())
    fns = functions(src)
    for entry in re.findall(r"PG_FUNCTION_INFO_V1\(\s*(\w+)\s*\)", src):
        body = fns.get(entry, "")
        ref = body.find("pdb_refuse_sql_text_under_scope(")
        spi = re.search(r"\bSPI_\w+\s*\(", body)
        need(ref >= 0 and (spi is None or ref < spi.start()),
             f"{path}: {entry} runs SQL text and must refuse under a scope at entry, before any SPI")
xf = functions(strip_c(open(EXPR).read()))
for entry in ("pdb_node_jsonb_check", "pdb_edge_jsonb_check"):
    body = xf.get(entry, "")
    ref = body.find("jsonb_check_refuse_scoped(")
    spi = body.find("SPI_connect")
    need(0 <= ref < spi, f"{EXPR}: {entry} must refuse under a scope or row security before it reads")
chk = xf.get("jsonb_check_refuse_scoped", "")
need("pdb_session_restricted" in chk and "pdb_row_security_restricts" in chk,
     f"{EXPR}: jsonb_check_refuse_scoped must test the restricted session and row security")

if bad:
    print("check-cypher-sql-scope: under an engine scope, Cypher may reach SQL the scope does not hold:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-cypher-sql-scope: OK ({len(nested)} nested-Cypher and {len(pure)} pure entries)")
PY
