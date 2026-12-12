#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-float-jsonb.sh -- a float the SQL under sql/ puts into JSONB goes
# through _pdb_float_jsonb (a row holding one through _pdb_row_jsonb), so
# a whole float stays a Cypher float.
#
# THE CLASS
#
# A Cypher float is held in JSONB as a number with at least one fraction
# digit; an integer has none.  PostgreSQL's own JSON builders write a
# double precision value with float8out's text: to_jsonb(1.0::float8) is
# 1, and jsonb_build_object('score', 3::float8) holds 3.  Such a float
# reaches Cypher, Bolt and every driver as an integer whenever its value
# happens to be whole.  _pdb_float_jsonb(float8) writes the text the
# Cypher engine writes for a float (cypher_make_jsonb_float): 1.0, 3.0,
# 100000000000000000000.0.
#
# THE RULE
#
# In the SQL under sql/ (the generated bundle and generated files left
# out):
#
#   - a value handed to to_jsonb, to_json, jsonb_build_object,
#     jsonb_build_array, json_build_object, json_build_array, jsonb_agg or
#     jsonb_object_agg that this check can see is a float goes through
#     _pdb_float_jsonb;
#   - a whole row written as JSON -- row_to_json, to_json, json_agg,
#     json_object_agg, or to_jsonb of a RECORD variable or a FROM item's
#     alias, dynamic SQL in string literals included -- goes through
#     _pdb_row_jsonb, which writes its float columns the same way;
#
# or the site is listed in EXEMPT with the reason it holds no Cypher
# float.  Every EXEMPT entry must still match a site the check sees, so
# the list cannot outlive the code; VIEW_FLOATS is held the same way.
#
# What the check sees as a float: an expression whose outermost
# operation yields double precision or real (or an array of either) -- a
# cast to one of them, an arithmetic operation or one of the listed
# functions over such a value, a variable, parameter or result column
# the same function declares with that type, a column a table, function
# or view in sql/ declares with that type when its relation is named in
# the same function's FROM or JOIN, a CASE, COALESCE, GREATEST, LEAST or
# NULLIF with such a branch, or a vector distance.  A cast to another
# type, a comparison or a boolean test is not a float.  It cannot see the
# columns of a loop variable (FOR rec IN SELECT ...) or of a relation it
# does not know; a float read that way must be cast where it is written.
#
# plexaridb_types holds the writers: a whole float from each module
# family read back through Cypher's valueType, and _pdb_float_jsonb's text
# compared with the Cypher engine's for the same floats.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 -I - <<'PY'
import re
import subprocess
import sys

HELPER = "_pdb_float_jsonb"
ROW_HELPER = "_pdb_row_jsonb"

# (file, function, the value's text with whitespace squeezed) -> why the
# value is not a float that reaches Cypher.
EXEMPT = {
    ("sql/extension/007_apoc.sql", "apoc_algo_shortestpath", "to_jsonb(u)"):
        "u is a bigint, a node id unnested from the path",
    ("sql/extension/007_apoc.sql", "apoc_text_split", "to_jsonb(part)"):
        "part is a text, a piece of the split string",
    ("sql/extension/025_apoc_meta_graph_procs.sql", "apoc_nodes_relationship_types",
     "to_jsonb(i)"): "i is a bigint node id from apoc__mg_node_ids",
    ("sql/extension/025_apoc_meta_graph_procs.sql", "apoc_nodes_relationships_exist",
     "to_jsonb(i)"): "i is a bigint node id from apoc__mg_node_ids",
    ("sql/modules/utilities/stats.sql", "pdb_approx_count_distinct", "row_to_json(t)"):
        "the row's text is hashed to count distinct rows, never returned; a float "
        "hashes alike in every row either way",
}

FLOAT_TYPE = r"(?:float8|float4|float|double\s+precision|real)"
FLOAT_TYPE_RE = re.compile(r"^" + FLOAT_TYPE + r"(?:\s*\(\s*\d+\s*\))?(?:\s*\[\s*\])*$", re.I)
# A view's columns carry no declared type in its text: its float columns
# are listed here, each held to a view of that name selecting a column of
# that name.
VIEW_FLOATS = {
    "pdb_edges": {"weight"},
    "pdb_edges_undirected": {"weight"},
    "apoc__graph_edges": {"weight"},
    "apoc__graph_nodes": {"vector_embedding"},
}
BUILDERS = {"to_jsonb", "to_json", "jsonb_build_object", "jsonb_build_array",
            "json_build_object", "json_build_array", "jsonb_agg", "jsonb_object_agg"}
# Functions returning double precision for any argument.
FLOAT_FUNCS = {"avg", "stddev", "stddev_pop", "stddev_samp", "variance", "var_pop",
               "var_samp", "sqrt", "cbrt", "power", "pow", "exp", "ln", "log10",
               "random", "degrees", "radians", "sin", "cos", "tan", "cot", "asin",
               "acos", "atan", "atan2", "sinh", "cosh", "tanh", "percentile_cont",
               "corr", "covar_pop", "covar_samp", "regr_slope", "regr_intercept",
               "regr_r2", "regr_avgx", "regr_avgy", "ts_rank", "ts_rank_cd",
               "similarity", "word_similarity", "strict_word_similarity",
               "cosine_distance", "l2_distance", "inner_product", "l1_distance",
               "date_part", "float8", "float4", "pi"}
# Functions returning their (first) argument's type.
PASS_FUNCS = {"coalesce", "greatest", "least", "nullif", "abs", "round", "trunc",
              "ceil", "ceiling", "floor", "sum", "min", "max", "sign"}
# A round, trunc or the like with a second argument takes numeric only.
NUMERIC_IF_TWO = {"round", "trunc"}
KEYWORDS = {"select", "from", "where", "and", "or", "not", "null", "true", "false",
            "case", "when", "then", "else", "end", "as", "is", "in", "distinct",
            "order", "by", "filter", "asc", "desc", "nulls", "first", "last",
            "returns", "return", "setof", "table", "out", "inout", "language",
            "declare", "begin", "if", "loop", "for", "into", "array", "default",
            "constant", "strict", "exists", "like", "ilike", "between", "using"}


def strip_sql(text):
    """Comments and string literals blanked (newlines kept); dollar-quoted
    function bodies kept, since they hold the code."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("--", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text[i] == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and text.startswith("''", j):
                    j += 2
                elif text[j] == "'":
                    break
                else:
                    j += 1
            out.append("'" + re.sub(r"[^\n]", " ", text[i + 1:j]) + "'")
            i = j + 1
        else:
            m = re.compile(r"\$[A-Za-z_]*\$").match(text, i) if text[i] == "$" else None
            out.append(m.group(0) if m else text[i])
            i += len(m.group(0)) if m else 1
    return "".join(out)


def match_paren(s, i):
    """Index of the ')' closing the '(' at s[i]."""
    depth = 0
    for j in range(i, len(s)):
        if s[j] == "(":
            depth += 1
        elif s[j] == ")":
            depth -= 1
            if depth == 0:
                return j
    return len(s)


def top_level(s):
    """s with every parenthesised part replaced by spaces of equal length."""
    out, depth = [], 0
    for c in s:
        if c == "(":
            depth += 1
            out.append(" ")
        elif c == ")":
            depth -= 1
            out.append(" ")
        else:
            out.append(c if depth == 0 else " ")
    return "".join(out)


def split_commas(s):
    t = top_level(s)
    parts, start = [], 0
    for i, c in enumerate(t):
        if c == ",":
            parts.append(s[start:i])
            start = i + 1
    parts.append(s[start:])
    return parts


def squeeze(s):
    return re.sub(r"\s+", " ", s).strip()


class Scope:
    def __init__(self, floats, aliases):
        self.floats = floats        # names this function declares as floats
        self.aliases = aliases      # alias -> float columns of what it names

    def column(self, qual, name):
        if qual is None:
            return any(name in cols for cols in self.aliases.values())
        return name in self.aliases.get(qual, ())


def is_float(expr, scope, depth=0):
    """True when the check can see expr yields double precision or real."""
    e = expr.strip()
    if not e or depth > 20:
        return False
    while e.startswith("(") and match_paren(e, 0) == len(e) - 1:
        e = e[1:-1].strip()
    t = top_level(e).lower()
    # A comparison or boolean test anywhere at the top yields a boolean.
    tt = re.sub(r"\bcase\b.*\bend\b", " ", t, flags=re.S)
    if re.search(r"(?<![:<>!=])(=|<>|!=|<=|>=)(?![>=])|(?<![<-])<(?![-=>#])|(?<![-=#])>(?!=)"
                 r"|\b(and|or|not|is|in|like|ilike|between|exists)\b|\?\|?|@>|<@|~", tt):
        if not re.search(r"<=>|<->|<#>", tt):
            return False
    # The outermost cast decides.
    m = re.search(r"::\s*([a-z_][a-z0-9_. ]*(?:\(\s*\d+\s*\))?(?:\[\])?)\s*$", t)
    if m and t.rstrip().endswith(m.group(0).strip()):
        return bool(FLOAT_TYPE_RE.match(m.group(1).strip()))
    m = re.match(r"cast\s*\(", t)
    if re.match(r"(?is)cast\s*\(", e) and match_paren(e, e.index("(")) == len(e) - 1:
        inner = e[e.index("(") + 1:-1]
        m = re.search(r"(?is)\bas\s+([a-z_][a-z0-9_ ]*?)\s*$", top_level(inner))
        return bool(m and FLOAT_TYPE_RE.match(m.group(1).strip()))
    # Vector distances yield double precision.
    if re.search(r"<=>|<->|<#>", t):
        return True
    # CASE: a float in any branch.
    if t.startswith("case") and t.rstrip().endswith("end"):
        body = e[4:e.lower().rstrip().rfind("end")]
        pieces = re.split(r"(?is)\b(when|then|else)\b", body)
        kind = None
        for p in pieces:
            pl = p.strip().lower()
            if pl in ("when", "then", "else"):
                kind = pl
                continue
            if kind in ("then", "else") and is_float(p, scope, depth + 1):
                return True
        return False
    # Arithmetic: a float on either side.
    ops = [i for i, c in enumerate(t) if c in "+-*/%^" and i > 0]
    if ops:
        cuts = [-1] + ops + [len(e)]
        return any(is_float(e[a + 1:b], scope, depth + 1) for a, b in zip(cuts, cuts[1:]))
    # A function call making up the whole expression.
    m = re.match(r"(?is)([a-z_][a-z0-9_]*\.)?([a-z_][a-z0-9_]*)\s*\(", e)
    if m and match_paren(e, m.end() - 1) == len(e) - 1:
        name = m.group(2).lower()
        args = split_commas(e[m.end():-1])
        if name in FLOAT_FUNCS:
            return True
        if name in NUMERIC_IF_TWO and len(args) > 1:
            return False
        if name in PASS_FUNCS:
            first = re.sub(r"(?is)\b(order\s+by|filter)\b.*$", "", args[0])
            return any(is_float(re.sub(r"(?i)^\s*distinct\b", "", a), scope, depth + 1)
                       for a in ([first] + args[1:]))
        return False
    # A name: declared float in this function, or a qualified column
    # declared float in sql/.
    m = re.fullmatch(r"(?is)(?:([a-z_][a-z0-9_]*)\.)?([a-z_][a-z0-9_]*)", e)
    if m:
        name = m.group(2).lower()
        qual = m.group(1).lower() if m.group(1) else None
        if qual is None and name in scope.floats:
            return True
        return scope.column(qual, name)
    return False


def builder_values(name, inner):
    """The arguments of one builder call whose value is written as JSON."""
    name = name.lower()
    args = split_commas(inner)
    if name in ("jsonb_agg", "jsonb_object_agg"):
        last = re.sub(r"(?is)\b(order\s+by)\b.*$", "", args[-1])
        args = args[:-1] + [last]
        args = [re.sub(r"(?i)^\s*distinct\b", "", a) for a in args]
        return args[1:] if name == "jsonb_object_agg" else args
    if name in ("jsonb_build_object", "json_build_object"):
        if args and args[0].strip().lower().startswith("variadic"):
            return []
        return args[1::2]
    return args


RELATION = re.compile(r"(?is)\bcreate\s+(?:or\s+replace\s+)?(?:(?:unlogged\s+|temp\s+|temporary\s+)?table"
                      r"(?:\s+if\s+not\s+exists)?|function|view)\s+(?:[a-z_][a-z0-9_]*\.)?([a-z_][a-z0-9_]*)")


def relations(text):
    """Each table, view or function in sql/ -> its columns of a float type:
    a table's columns, a function's TABLE and OUT columns."""
    rel = {}
    for m in RELATION.finditer(text):
        name = m.group(1).lower()
        i = text.find("(", m.end())
        if i < 0:
            continue
        cols = text[i + 1:match_paren(text, i)]
        if re.search(r"(?is)\bfunction\s*$", text[m.start():m.start() + 40].split(name)[0]) or \
                "function" in text[m.start():m.end()].lower():
            outs = [c for c in split_commas(cols) if re.match(r"(?is)\s*(out|inout)\b", c)]
            j = match_paren(text, i)
            r = re.match(r"(?is)\s*returns\s+table\s*\(", text[j + 1:])
            if r:
                k = j + 1 + r.end() - 1
                outs += split_commas(text[k + 1:match_paren(text, k)])
            cols = ",".join(outs)
        rel.setdefault(name, set()).update(
            c for c in declared_floats(cols))
    return rel


def aliases(part, rel):
    """alias -> float columns, for each table or function in rel that part
    names in a FROM or JOIN (with or without an alias)."""
    out = {}
    for m in re.finditer(r"(?is)\b(?:from|join|,)\s+(?:lateral\s+)?(?:[a-z_][a-z0-9_]*\.)?"
                         r"([a-z_][a-z0-9_]*)\s*", part):
        name = m.group(1).lower()
        if name not in rel:
            continue
        end = m.end()
        if part[end:end + 1] == "(":
            end = match_paren(part, end) + 1
        a = re.match(r"(?is)\s*(?:as\s+)?([a-z_][a-z0-9_]*)", part[end:])
        out.setdefault(name, set()).update(rel[name])
        if a and a.group(1).lower() not in KEYWORDS | {"on", "join", "left", "right",
                                                       "inner", "cross", "full", "with",
                                                       "group", "limit", "having", "union"}:
            out.setdefault(a.group(1).lower(), set()).update(rel[name])
    return out


def declared_floats(text):
    """Names declared with a float type or an array of one: parameters,
    OUT and TABLE columns, variables, table columns."""
    names = set()
    for m in re.finditer(r"(?is)\b([a-z_][a-z0-9_]*)\s+(?:in\s+|out\s+|inout\s+)?"
                         + FLOAT_TYPE + r"(?:\s*\(\s*\d+\s*\))?(?!\s*\()(?![a-z0-9_])",
                         text):
        n = m.group(1).lower()
        if n not in KEYWORDS:
            names.add(n)
    return names


def comments_only(text):
    """Comments blanked, newlines kept; string literals kept."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("--", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text[i] == "'":
            j = i + 1
            while j < n and not (text[j] == "'" and not text.startswith("''", j)):
                j += 2 if text.startswith("''", j) else 1
            out.append(text[i:j + 1])
            i = j + 1
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def pieces_of(text):
    """(start, end, function name) of each function's text, and the text
    before the first."""
    starts = [(m.start(), m.group(1).lower()) for m in FUNC.finditer(text)]
    bounds = starts + [(len(text), None)]
    return [(0, starts[0][0] if starts else len(text), None)] + \
           [(s, e, n) for (s, n), (e, _) in zip(starts, bounds[1:])]


files = [f for f in subprocess.run(["git", "ls-files", "sql/*.sql", "sql/**/*.sql"],
                                   capture_output=True, text=True, check=True).stdout.split()
         if "/versions/" not in f and "/generated/" not in f]
texts = {f: strip_sql(open(f, errors="replace").read()) for f in sorted(set(files))}
rel = {}
bad, seen = [], set()
for text in texts.values():
    for k, v in relations(text).items():
        rel.setdefault(k, set()).update(v)
# pdb_edges is a view over the topology and payload tables, so no CREATE
# TABLE declares its columns; its weight is the payload's REAL.
if not re.search(r"(?is)create\s+or\s+replace\s+view\s+pdb_edges\b[^;]*\bAS\s+weight\b",
                 "\n".join(texts.values())):
    sys.exit("check-float-jsonb: the pdb_edges view no longer selects a weight column")
rel.setdefault("pdb_edges", set()).add("weight")
# A function returning SETOF a table or view has that relation's columns:
# the SQL scope helpers (plexaridb._pdb_scope_edges and the like) stand
# in for the tables they read.
for text in texts.values():
    for m in re.finditer(r"(?is)\bcreate\s+(?:or\s+replace\s+)?function\s+(?:[a-z_]+\.)?"
                         r"([a-z_][a-z0-9_]*)\s*\(", text):
        r = re.match(r"(?is)\s*returns\s+setof\s+(?:[a-z_]+\.)?([a-z_][a-z0-9_]*)",
                     text[match_paren(text, m.end() - 1) + 1:])
        if r and r.group(1).lower() in rel:
            rel.setdefault(m.group(1).lower(), set()).update(rel[r.group(1).lower()])
bodies = {}
for text in texts.values():
    for m in re.finditer(r"(?is)\bcreate\s+(?:or\s+replace\s+)?view\s+(?:[a-z_]+\.)?"
                         r"([a-z_][a-z0-9_]*)\b[^;]*", text):
        bodies.setdefault(m.group(1).lower(), []).append(m.group(0))
for view, cols in VIEW_FLOATS.items():
    for col in cols:
        # The view names the column, or selects every column of a view
        # or table that has it.
        if not any(re.search(r"(?i)\b" + col + r"\b", b)
                   or ("*" in b and any(re.search(r"(?i)\b" + v + r"\b", b)
                                        for v, c in list(VIEW_FLOATS.items()) + list(rel.items())
                                        if v != view and col in c))
                   for b in bodies.get(view, [])):
            bad.append(f"VIEW_FLOATS names {view}.{col}, which no view in sql/ selects now")
    rel.setdefault(view, set()).update(cols)

FUNC = re.compile(r"(?is)\bcreate\s+(?:or\s+replace\s+)?(?:function|procedure)\s+"
                  r"(?:[a-z_][a-z0-9_]*\.)?([a-z_][a-z0-9_]*)")
CALL = re.compile(r"(?is)(?<![a-z0-9_.])(?:pg_catalog\.)?(" + "|".join(sorted(BUILDERS))
                  + r")\s*\(")

def row_names(part):
    """Names a whole row goes by in part: variables declared RECORD or
    %ROWTYPE, and the aliases of FROM and JOIN items."""
    names = set(n.lower() for n in re.findall(
        r"(?im)^\s*([a-z_][a-z0-9_]*)\s+(?:record|[a-z_][a-z0-9_.]*%rowtype)\s*;", part))
    for m in re.finditer(r"(?is)\b(?:from|join)\s+(?:lateral\s+)?", part):
        i = m.end()
        if part[i:i + 1] == "(":
            i = match_paren(part, i) + 1
        else:
            w = re.match(r"(?is)[a-z_][a-z0-9_.]*\s*", part[i:])
            if not w:
                continue
            i += w.end()
            if part[i:i + 1] == "(":
                i = match_paren(part, i) + 1
        a = re.match(r"(?is)\s*(?:as\s+)?([a-z_][a-z0-9_]*)", part[i:])
        if a and a.group(1).lower() not in KEYWORDS | {"on", "join", "left", "right", "inner",
                                                       "cross", "full", "with", "group",
                                                       "limit", "having", "union", "offset"}:
            names.add(a.group(1).lower())
    return names


# Writers of a whole row: every column goes through float8out's text.
ROW_WRITER = re.compile(r"(?is)(?<![a-z0-9_.])(?:pg_catalog\.)?(row_to_json|to_json|json_agg|"
                        r"json_object_agg|to_jsonb)\s*\(")

for f, text in texts.items():
    # Comments blanked, string literals kept: dynamic SQL is written in them.
    code = comments_only(open(f, errors="replace").read())
    for s0, e0, fname in pieces_of(code):
        part = code[s0:e0]
        rows = row_names(part)
        for m in ROW_WRITER.finditer(part):
            close = match_paren(part, m.end() - 1)
            arg = squeeze(part[m.end():close])
            name = m.group(1).lower()
            if name == "to_jsonb" and arg.lower() not in rows:
                continue
            key = (f, fname, squeeze(part[m.start():close + 1]))
            if key in EXEMPT:
                seen.add(key)
                continue
            line = code.count("\n", 0, s0 + m.start()) + 1
            bad.append(f"{f}:{line}: {fname or 'top level'}: {key[2][:80]!r} writes a whole "
                       f"row with float8out's text for its float columns: use {ROW_HELPER}(row), "
                       f"or list it in EXEMPT with why the row's floats do not reach Cypher")

for f, text in texts.items():
    starts = [(m.start(), m.group(1).lower()) for m in FUNC.finditer(text)]
    bounds = starts + [(len(text), None)]
    pieces = [(0, starts[0][0] if starts else len(text), None)] + \
             [(s, e, n) for (s, n), (e, _) in zip(starts, bounds[1:])]
    for s, e, fname in pieces:
        part = text[s:e]
        scope = Scope(declared_floats(part), aliases(part, rel))
        for m in CALL.finditer(part):
            close = match_paren(part, m.end() - 1)
            for v in builder_values(m.group(1), part[m.end():close]):
                if HELPER in v or not is_float(v, scope):
                    continue
                key = (f, fname, squeeze(v))
                if key in EXEMPT:
                    seen.add(key)
                    continue
                line = text.count("\n", 0, s + m.start()) + 1
                bad.append(f"{f}:{line}: {fname or 'top level'}: {m.group(1)} writes the "
                           f"float {squeeze(v)[:80]!r} with float8out's text: wrap it in "
                           f"{HELPER}(), or list it in EXEMPT with why it is not a Cypher float")
for key in EXEMPT:
    if key not in seen:
        bad.append(f"EXEMPT names {key[0]} {key[1]} {key[2]!r}, which no builder writes now")

if bad:
    print("check-float-jsonb: a float written to JSONB without its fraction digit")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-float-jsonb: OK")
PY
