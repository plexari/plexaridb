#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-filter-alias.sh -- a SQL fragment reads a node through the alias
# the statement it lands in gives that node.
#
# THE CLASS
#
# Several emitters build a WHERE fragment in one place and append it to a
# statement built in another.  The fragment names the node's pdb_nodes row
# by alias, so whoever picks the alias must be whoever writes the join.
# When the producer picked it -- the count pushdowns' destination filter
# written against n while the counts join dst, the geospatial pre-filter
# written into the plan as n (or _s) while the scan-and-hop fusion joins
# n_dst, the multi-hop collapse n1..nk and an unfiltered scan no alias --
# the statement failed with "missing FROM-clause entry" at the defaults.
#
# THE RULE
#
#   1. try_translate_filter_to_sql (cypher_exec_agg.c) takes the alias as
#      its node_alias parameter and its body holds no string literal.
#   2. Every call passes the alias as a string literal.  The calling
#      function, and every function it hands its filter_sql to, joins
#      pdb_nodes under exactly that alias.
#   3. Every function that names a variable filter_sql is one of those, and
#      names it only as a declaration, the translator's result, a NULL
#      test, the argument of appendStringInfoString, or an argument to
#      another function in the file (which item 2 then checks).
#   4. A plan node stores no SQL that names a row: every char * member of
#      src/query/cypher/cypher_plan.h whose name holds "sql" is listed in
#      PLAN_SQL_FIELDS with the reason it names none.  A plan records
#      values (the geospatial range is a CypherSpatialBox) and the executor
#      renders them.
#   5. A function in src/query that returns SQL text (char *) reads no
#      column through a fixed alias (n.properties, dst.node_id) unless it is
#      listed in WHOLE_STATEMENTS: a fragment's alias comes from its caller.
#   6. cypher_append_spatial_box_sql and its append_spatial_* helpers hold
#      no alias of their own, and each
#      call passes either string literals (directly or as the two arms of
#      a ?:) that the calling function gives a pdb_nodes row -- "pdb_nodes"
#      itself for a table read under its own name -- or a buffer the
#      function formats with snprintf to a pattern its file joins
#      ("pdb_nodes n%d ON").  A scan's range (scan->spatial_box) never
#      goes under a destination alias (n, n_dst, dst), nor a hop's under a
#      source alias (_s, pdb_nodes, n_src, src).
#
#   The join is looked for anywhere in the function's text, not in the
#   statement the fragment is appended to: a function building two
#   statements, only one of which joins the alias, passes.  A listed entry
#   that no longer exists fails.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys
from pathlib import Path

TRANSLATOR = "try_translate_filter_to_sql"
SRC = Path("src/query/cypher/cypher_exec_agg.c")

errors = []


def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def functions(path):
    """(name, line, body) for each top-level function definition."""
    lines = strip_comments(path.read_text()).split("\n")
    out = []
    depth = 0
    cand = None
    name = None
    start = 0
    body = []
    for i, line in enumerate(lines):
        if depth == 0:
            m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*\(", line)
            if m:
                cand = (m.group(1), i + 1)
        opens = line.count("{")
        closes = line.count("}")
        if depth == 0 and opens > 0 and cand is not None and name is None:
            name, start = cand
            body = []
        if name is not None:
            body.append(line)
        depth += opens - closes
        if depth == 0 and name is not None and closes > 0:
            out.append((name, start, "\n".join(body)))
            name = None
            cand = None
    return out


def call_args(body, fname):
    """The argument lists of each call of fname in body, split at top-level commas."""
    out = []
    for m in re.finditer(rf"\b{fname}\s*\(", body):
        i = m.end()
        depth = 1
        args = []
        cur = ""
        in_str = False
        while i < len(body) and depth > 0:
            c = body[i]
            if in_str:
                cur += c
                if c == "\\":
                    cur += body[i + 1]
                    i += 1
                elif c == '"':
                    in_str = False
            elif c == '"':
                in_str = True
                cur += c
            elif c == "(":
                depth += 1
                cur += c
            elif c == ")":
                depth -= 1
                if depth > 0:
                    cur += c
            elif c == "," and depth == 1:
                args.append(cur.strip())
                cur = ""
            else:
                cur += c
            i += 1
        args.append(cur.strip())
        out.append(args)
    return out


def joins_alias(body, alias):
    lit = " ".join(re.findall(r'"((?:[^"\\]|\\.)*)"', body))
    return re.search(rf"\bpdb_nodes\s+{re.escape(alias)}\s+ON\b", lit) is not None


funcs = {name: (line, body) for name, line, body in functions(SRC)}

# 1. the translator chooses no alias
if TRANSLATOR not in funcs:
    errors.append(f"{SRC}: {TRANSLATOR} is not defined")
else:
    line, body = funcs[TRANSLATOR]
    text = strip_comments(SRC.read_text())
    if not re.search(rf"^{TRANSLATOR}\s*\([^)]*const\s+char\s*\*\s*node_alias\s*\)\s*\{{",
                     text, re.M):
        errors.append(f"{SRC}:{TRANSLATOR} (line {line}): its last parameter must be "
                      f"const char *node_alias")
    inner = body.split("{", 1)[1]
    lits = re.findall(r'"((?:[^"\\]|\\.)*)"', inner)
    if lits:
        errors.append(f"{SRC}:{TRANSLATOR} (line {line}): holds string literals "
                      f"{lits}; the alias must come from node_alias")

# 2. each caller names the alias it, and every function it hands the
#    fragment to, joins
checked = set()
callers = 0
for name, (line, body) in funcs.items():
    if name == TRANSLATOR:
        continue
    calls = call_args(body, TRANSLATOR)
    if not calls:
        continue
    callers += 1
    aliases = set()
    for args in calls:
        if len(args) != 3 or not re.fullmatch(r'"[A-Za-z_][A-Za-z0-9_]*"', args[-1]):
            errors.append(f"{SRC}:{name} (line {line}): calls {TRANSLATOR} with "
                          f"{args[-1] if args else '()'} as the alias; pass the "
                          f"alias its SQL joins as a string literal")
            continue
        aliases.add(args[-1].strip('"'))
    if len(aliases) > 1:
        errors.append(f"{SRC}:{name} (line {line}): translates under several aliases "
                      f"{sorted(aliases)}; one filter_sql cannot serve them all")
        continue
    if not aliases:
        continue
    alias = aliases.pop()
    consumers = []
    if re.search(r"\bappendStringInfoString\s*\([^,]+,\s*filter_sql\s*\)", body):
        consumers.append(name)
    for other in funcs:
        if other == name:
            continue
        for args in call_args(body, other):
            if "filter_sql" in args:
                consumers.append(other)
                break
    if not consumers:
        errors.append(f"{SRC}:{name} (line {line}): translates a filter nothing appends")
    for c in consumers:
        checked.add(c)
        if not joins_alias(funcs[c][1], alias):
            errors.append(f"{SRC}:{c} (line {funcs[c][0]}): appends a filter translated "
                          f"against alias {alias} (by {name}) but joins no "
                          f"\"pdb_nodes {alias} ON\"")

if callers == 0:
    errors.append(f"{SRC}: no caller of {TRANSLATOR} found")

# 3. no unchecked consumer: every function naming filter_sql is a caller or
#    a checked consumer, and names it only in the forms this check reads, so
#    a fragment cannot reach SQL another way (appendStringInfo with %s, a
#    struct field, a pointer to it) unseen.
READ_FORMS = [
    r"\bchar\s*\*\s*filter_sql\b",
    rf"\bfilter_sql\s*=\s*{TRANSLATOR}\s*\(",
    r"\bfilter_sql\s*[!=]=\s*NULL\b",
    r"\bif\s*\(\s*filter_sql\s*\)",
    r"\bappendStringInfoString\s*\(\s*&?\w+\s*,\s*filter_sql\s*\)",
]
for name, (line, body) in funcs.items():
    uses = len(re.findall(r"\bfilter_sql\b", body))
    if uses == 0:
        continue
    if name not in checked and not call_args(body, TRANSLATOR):
        errors.append(f"{SRC}:{name} (line {line}): names filter_sql, but no caller of "
                      f"{TRANSLATOR} hands it one, so its alias is unchecked")
        continue
    read = sum(len(re.findall(p, body)) for p in READ_FORMS)
    for other in funcs:
        if other != name:
            read += sum(a.count("filter_sql") for args in call_args(body, other)
                        for a in args if a == "filter_sql")
    if uses != read:
        errors.append(f"{SRC}:{name} (line {line}): names filter_sql {uses} times, "
                      f"{read} of them in a form this check reads (a declaration, the "
                      f"translator's result, a NULL test, appendStringInfoString, an "
                      f"argument to a checked function); use one of those forms")

# 4. plan nodes store no SQL naming a row
PLAN_H = Path("src/query/cypher/cypher_plan.h")
PLAN_SQL_FIELDS = {
    "id_subquery_sql":
        "a whole SELECT of node ids the query passed to pdb_sql(); the "
        "consumer writes <its alias>.node_id IN (...) around it",
    "id_subquery_sql_param_name":
        "the name of a parameter holding such a SELECT",
    "dst_id_subquery_sql":
        "the destination's form of id_subquery_sql",
    "dst_id_subquery_sql_param_name":
        "the name of a parameter holding the destination's SELECT",
}
fields = set(re.findall(r"^\s+(?:const\s+)?char\s*\*+\s*(\w*sql\w*)\s*;",
                        strip_comments(PLAN_H.read_text()), re.M | re.I))
for f in sorted(fields - set(PLAN_SQL_FIELDS)):
    errors.append(f"{PLAN_H}: plan field {f} holds SQL text; store values and render them "
                  f"in the executor under its alias, or list the field with why it names no row")
for f in sorted(set(PLAN_SQL_FIELDS) - fields):
    errors.append(f"{PLAN_H}: PLAN_SQL_FIELDS lists {f}, which is no longer a field")

# 5. a function returning SQL text takes its alias from the caller
WHOLE_STATEMENTS = {
    "src/query/cypher/cypher_exec_mutate.c:cypher_edge_insert_sql":
        "returns a whole INSERT statement whose aliases it declares itself",
}
COLS = r"(?:properties|node_id|node_labels|node_type|from_node|to_node|edge_type|edge_id|in_default)"
seen_whole = set()
all_funcs = {}
for path in sorted(Path("src/query").rglob("*.c")):
    text = strip_comments(path.read_text())
    for name, line, body in functions(path):
        all_funcs[(str(path), name)] = (line, body)
    for m in re.finditer(r"^(?:static\s+)?(?:const\s+)?char\s*\*\s*\n?([A-Za-z_]\w*)\s*\(", text, re.M):
        name = m.group(1)
        key = f"{path}:{name}"
        body = next((b for n, _, b in functions(path) if n == name), None)
        if body is None:
            continue
        lit = " ".join(re.findall(r'"((?:[^"\\]|\\.)*)"', body))
        fixed = sorted(set(re.findall(rf"(?<![%\w])([A-Za-z_]\w*)\.{COLS}\b", lit)))
        if not fixed:
            continue
        if key in WHOLE_STATEMENTS:
            seen_whole.add(key)
            continue
        errors.append(f"{key} (line {text[:m.start()].count(chr(10)) + 1}): returns SQL text "
                      f"reading columns through the fixed alias(es) {fixed}; take the alias "
                      f"from the caller")
for key in sorted(set(WHOLE_STATEMENTS) - seen_whole):
    errors.append(f"{key}: listed in WHOLE_STATEMENTS, but no such function reads a fixed alias")

# 6. the geospatial range renders under its caller's alias
RENDER = "cypher_append_spatial_box_sql"
SRC_ALIASES = {"_s", "pdb_nodes", "n_src", "src"}
DST_ALIASES = {"n", "n_dst", "dst"}
render_calls = 0
for (path, name), (line, body) in all_funcs.items():
    if name == RENDER or name.startswith("append_spatial_"):
        lit = " ".join(re.findall(r'"((?:[^"\\]|\\.)*)"', body))
        if re.search(rf"(?<![%\w])[A-Za-z_]\w*\.{COLS}\b", lit):
            errors.append(f"{path}:{name} (line {line}): names a column through a fixed alias")
        continue
    for args in call_args(body, RENDER):
        render_calls += 1
        if len(args) != 3:
            errors.append(f"{path}:{name} (line {line}): calls {RENDER} with {len(args)} arguments")
            continue
        a = args[1]
        lits = re.fullmatch(r'"(\w+)"', a)
        cond = re.fullmatch(r'[^?"]+\?\s*"(\w+)"\s*:\s*"(\w+)"', a)
        var = re.fullmatch(r"[A-Za-z_]\w*", a)
        if lits or cond:
            # The scan's range goes under a source alias and a hop's under a
            # destination alias: a function joining both ends cannot swap
            # them unseen.
            side = "source" if re.fullmatch(r"scan->spatial_box", args[2]) else "destination"
            for al in ([lits.group(1)] if lits else [cond.group(1), cond.group(2)]):
                if al in (DST_ALIASES if side == "source" else SRC_ALIASES):
                    errors.append(f"{path}:{name} (line {line}): renders the {side}'s "
                                  f"geospatial range ({args[2]}) under alias {al}, which "
                                  f"names the other end")
                strs = re.findall(r'"((?:[^"\\]|\\.)*)"', body)
                if al == "pdb_nodes":
                    ok = any(re.search(r"\bFROM\s+pdb_nodes\b", x) for x in strs)
                else:
                    ok = any(re.search(rf"\bpdb_nodes\s+{al}(\s|$)", x) or
                             re.match(rf"\s*{al}\s+(ON|WHERE)\b", x) for x in strs)
                if not ok:
                    errors.append(f"{path}:{name} (line {line}): renders the geospatial range "
                                  f"under alias {al}, which it gives no pdb_nodes row")
        elif var:
            fm = re.search(rf'\bsnprintf\s*\(\s*{a}\s*,\s*sizeof\s*\(\s*{a}\s*\)\s*,\s*"([^"]+)"', body)
            ftext = strip_comments(Path(path).read_text())
            if not fm or not re.search(rf'"[^"]*\bpdb_nodes\s+{re.escape(fm.group(1))}\s+ON\b', ftext):
                errors.append(f"{path}:{name} (line {line}): renders the geospatial range under "
                              f"{a}, which is not formatted to a pattern its file joins as pdb_nodes")
        else:
            errors.append(f"{path}:{name} (line {line}): renders the geospatial range under "
                          f"{a}; pass literals, a ?: of literals or a formatted buffer")
if render_calls == 0:
    errors.append(f"src/query: no call of {RENDER} found")

if errors:
    print("check-filter-alias: FAILED")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print(f"check-filter-alias: OK -- {callers} filter callers, {len(checked)} consumers, "
      f"{render_calls} geospatial renders, {len(fields)} plan SQL fields on their aliases")
PY
