#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-function-volatility.sh -- the volatility labels the function policy
# trusts are honest.
#
# THE CLASS
#
# Cypher reaches the extension's apoc_* SQL functions through the
# expression bridge (cypher_call_func), and the function policy there lets
# an IMMUTABLE or STABLE function run under plexaridb.allowed_operations =
# 'read': PostgreSQL refuses a write inside a non-volatile function.  That
# holds only while the label is true.  A STABLE function that calls a
# VOLATILE writer -- directly, through a pdb_* helper, or through EXECUTE --
# writes under 'read', and PostgreSQL does not propagate volatility through
# calls (a STABLE function that calls nextval advances a sequence).  A C
# function's label is not enforced at all.
#
# THE RULE
#
# Over every function the extension's SQL defines (sql/extension/0*.sql and
# sql/modules/**/*.sql; the last definition of a name wins, every overload
# counted):
# 1. no apoc_* function is SECURITY DEFINER;
# 2. a non-volatile apoc_* SQL or PL/pgSQL function reaches, through the
#    bodies of the functions it calls (any the extension's SQL defines,
#    transitively), no VOLATILE function and no write PostgreSQL allows
#    there: EXECUTE, a sequence or setting function, pg_notify, a large
#    object writer or dblink;
#    (a VOLATILE C callee on the reviewed read-only list below is no write);
# 3. every C apoc_* function is classified by the policy in
#    src/query/cypher/cypher_func.c: by a family entry (fn_policy_table) or
#    on the reviewed list (fn_policy_c_reviewed);
# 4. every name the policy lists exactly is a function the SQL defines, and
#    every name on its reviewed read-only list of VOLATILE functions is
#    VOLATILE (a label that changes must be reviewed again);
# 5. every function the policy trusts because it runs Cypher (apoc_cypher_*,
#    apoc_case) reaches pdb_cypher, whose statement allowed_operations
#    checks, and nothing on the way runs EXECUTE, a sequence function or an
#    unreviewed VOLATILE C function.
#
# KNOWN LIMITS: a callee named in dynamic SQL text is not followed (EXECUTE
# itself fails rule 2); a call through an operator or a cast is not seen.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys

files = sorted(glob.glob("sql/extension/0*.sql")) + \
    sorted(glob.glob("sql/modules/**/*.sql", recursive=True))

HEAD = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?"
                  r"(\"?[A-Za-z_][A-Za-z0-9_]*\"?)\s*\(", re.I)
defs = {}       # name -> {(file, line): {vol, lang, secdef, body}}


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
    for m in HEAD.finditer(text):
        end, body = statement_end(text, m.end())
        stmt = text[m.start():end]
        bare = stmt.replace(body, " ") if body else stmt
        name = m.group(1).strip('"').lower()
        vol = re.search(r"\b(IMMUTABLE|STABLE|VOLATILE)\b", bare, re.I)
        lang = re.search(r"\bLANGUAGE\s+'?(\w+)'?", bare, re.I)
        defs.setdefault(name, {})[(f, text.count("\n", 0, m.start()) + 1)] = {
            "vol": (vol.group(1).upper() if vol else "VOLATILE"),
            "lang": (lang.group(1).lower() if lang else "sql"),
            "secdef": bool(re.search(r"\bSECURITY\s+DEFINER\b", bare, re.I)),
            "body": re.sub(r"--[^\n]*", "", body),
        }

# The last definition of an overload wins; overloads are not told apart by
# signature here, so a name is volatile when any definition of it is.
def overloads(name):
    return list(defs.get(name, {}).values())


def is_volatile(name):
    return any(d["vol"] == "VOLATILE" for d in overloads(name))


# Any name called like a function; only those the extension's SQL defines
# are followed (a built-in is judged by WRITE below).
CALL = re.compile(r"\b([a-z_][a-z0-9_]*)\s*\(", re.I)

# C functions the non-volatile apoc_* functions call, labelled VOLATILE by
# PostgreSQL's default and reviewed to write nothing: each runs read-only
# SQL (SPI read_only) or reads the graph store.
C_CALLEES_READ_ONLY = {
    "pdb_dijkstra_path",        # traversal/dijkstra.c
    "pdb_astar_path",           # traversal/astar.c
    "pdb_k_shortest_paths",     # traversal/k_shortest_paths.c
    "pdb_induced_subgraph",     # sampling/subgraph.c
    "pdb_find_shortest_path",   # graph_traversal.c and the store's walk
}
# Writes PostgreSQL lets a non-volatile function make, or that no label
# shows: dynamic SQL, sequences, settings, notifications, large objects and
# another connection.
WRITE = re.compile(r"\bEXECUTE\b|\b(?:nextval|setval|set_config|pg_notify|lo_import|lo_unlink"
                   r"|lo_create|lo_creat|lo_from_bytea|lo_put|lo_truncate|dblink\w*)\s*\(", re.I)

bad = []
for name in sorted(defs):
    if not name.startswith("apoc_"):
        continue
    for (f, line), d in defs[name].items():
        if d["secdef"]:
            bad.append(f"{f}:{line}: {name} is SECURITY DEFINER")
        if d["lang"] == "c" or d["vol"] == "VOLATILE":
            continue
        seen, stack, why = set(), [(name, d["body"], [name])], None
        while stack and why is None:
            cur, body, path = stack.pop()
            if WRITE.search(body):
                why = " -> ".join(path) + f" runs {WRITE.search(body).group(0).strip()}"
                break
            for callee in sorted(set(c.lower() for c in CALL.findall(body))):
                if callee in seen or callee not in defs:
                    continue
                seen.add(callee)
                if callee in C_CALLEES_READ_ONLY and \
                        all(cd["lang"] == "c" for cd in overloads(callee)):
                    continue
                if is_volatile(callee):
                    why = " -> ".join(path + [callee]) + " (VOLATILE)"
                    break
                for cd in overloads(callee):
                    if cd["lang"] != "c":
                        stack.append((callee, cd["body"], path + [callee]))
        if why:
            bad.append(f"{f}:{line}: {name} is {d['vol']} but reaches a write: {why}")

# The policy's lists, from its source.
src = open("src/query/cypher/cypher_func.c").read()
table = re.search(r"fn_policy_table\[\]\s*=\s*\{(.*?)\n\};", src, re.S)
reviewed = re.search(r"fn_policy_c_reviewed\[\]\s*=\s*\{(.*?)\n\};", src, re.S)
if not table or not reviewed:
    print("check-function-volatility: the policy's tables were not found in cypher_func.c")
    sys.exit(1)
entries = [(e, pre, re.sub(r"\s+", "", ops)) for e, pre, ops in
           re.findall(r'\{"([a-z0-9_]+)",\s*(true|false),\s*([A-Z0-9_| ]+?)\s*\}', table.group(1))]
c_reviewed = re.findall(r'"([a-z0-9_]+)"', reviewed.group(1))


# Exact entries the policy trusts because they run Cypher (rule 5); the
# prefix entries with no operations are trusted for the same reason.
CYPHER_RUNNERS = ("apoc_case",)


def classified_by_table(name):
    return any((pre == "true" and name.startswith(e)) or (pre == "false" and name == e)
               for e, pre, _ in entries)


for name in sorted(defs):
    if not name.startswith("apoc_"):
        continue
    if any(d["lang"] == "c" for d in overloads(name)) and \
            not classified_by_table(name) and name not in c_reviewed:
        bad.append(f"{name}: a C function the bridge reaches that the policy does not classify "
                   "(fn_policy_table or fn_policy_c_reviewed in cypher_func.c)")
for e, pre, ops in entries:
    if pre == "false" and e not in defs:
        bad.append(f"fn_policy_table names {e}, which the extension's SQL does not define")
    if pre == "false" and ops == "0" and e not in CYPHER_RUNNERS and not is_volatile(e):
        bad.append(f"fn_policy_table lists {e} as a read-only VOLATILE function, but it is not "
                   "VOLATILE: review the entry")
for e in c_reviewed:
    if e not in defs or not any(d["lang"] == "c" for d in overloads(e)):
        bad.append(f"fn_policy_c_reviewed names {e}, which is no C function of the extension's")

# 5. The functions the policy trusts because they run Cypher (a prefix
#    entry with no operations, and apoc_case) run it through pdb_cypher,
#    whose statement allowed_operations checks: each reaches pdb_cypher,
#    and nothing on the way runs EXECUTE, a sequence function or a
#    VOLATILE C function (pdb_cypher aside, and the reviewed read-only
#    callees).
runner_prefixes = [e for e, pre, ops in entries if pre == "true" and ops == "0"]
runner_names = [e for e, pre, ops in entries if pre == "false" and e in CYPHER_RUNNERS]
for name in sorted(defs):
    if not (any(name.startswith(p) for p in runner_prefixes) or name in runner_names):
        continue
    for (f, line), d in defs[name].items():
        if d["lang"] == "c":
            bad.append(f"{f}:{line}: {name} is trusted to run Cypher but is a C function")
            continue
        seen, stack, why, reached = set(), [(name, d["body"], [name])], None, False
        while stack and why is None:
            cur, body, path = stack.pop()
            if WRITE.search(body):
                why = " -> ".join(path) + f" runs {WRITE.search(body).group(0).strip()}"
                break
            for callee in sorted(set(c.lower() for c in CALL.findall(body))):
                if callee == "pdb_cypher":
                    reached = True
                    continue
                if callee in seen or callee not in defs:
                    continue
                seen.add(callee)
                if all(cd["lang"] == "c" for cd in overloads(callee)):
                    if is_volatile(callee) and callee not in C_CALLEES_READ_ONLY:
                        why = " -> ".join(path + [callee]) + " (a VOLATILE C function)"
                        break
                    continue
                for cd in overloads(callee):
                    if cd["lang"] != "c":
                        stack.append((callee, cd["body"], path + [callee]))
        if why:
            bad.append(f"{f}:{line}: {name} is trusted to run Cypher but reaches a write "
                       f"of its own: {why}")
        elif not reached:
            bad.append(f"{f}:{line}: {name} is trusted to run Cypher but never calls pdb_cypher")

if bad:
    print("check-function-volatility: a function the policy trusts may write under 'read':")
    print("\n".join("  " + b for b in bad))
    print("Label the function VOLATILE (and classify it in the policy in cypher_func.c),")
    print("or remove the write from its body; a function trusted to run Cypher runs it")
    print("through pdb_cypher.")
    sys.exit(1)
apoc = [n for n in defs if n.startswith("apoc_")]
print(f"check-function-volatility: {len(apoc)} apoc_* functions; no non-volatile one reaches "
      f"a write, none is SECURITY DEFINER, every C one is classified, every Cypher runner "
      f"runs through pdb_cypher")
PY
