#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-sql-text-runners.sh -- a caller's text reaches the extension's SQL
# only escaped, or through a function listed as running it.
#
# THE CLASS
#
# The extension's functions are reachable from Cypher (CALL ns.fn names
# the SQL function ns_fn), and many build SQL from their arguments.  Each
# of these ways of doing it runs a caller's text as SQL with the caller's
# rights: wrapping a property name in a fixed $key$ dollar-quote; putting
# a sort key, a direction, column names or trigger operations into
# dynamic SQL raw; splicing quote_literal()'s output inside another
# literal, which quotes nothing; and doubling quotes by hand, which holds
# only while standard_conforming_strings is on (a session may turn it
# off).
#
# THE RULE
#
# Every place a function's caller-supplied text (a text, varchar, name,
# char, json or jsonb argument, or an array of one) reaches SQL text is
# escaped, or the function is listed below.  Escaped means: a bound
# parameter (EXECUTE ... USING, SPI_execute_with_args); quote_ident /
# quote_literal / quote_nullable, or format's %I / %L, outside any literal
# of the SQL being built; a cast to a number, boolean or date type; a CASE
# whose results are literals; a variable an IF ... THEN RAISE holds to a
# list of literals or to an anchored pattern of name characters; the
# sanitisers pdb_sql_keyword, pdb_sql_keyword_list, pdb_sql_identifier_list;
# a function of the extension's whose text arguments reach its result only
# escaped (found, not listed); in C, quote_literal_cstr / quote_identifier
# and the validators listed in C_VALIDATORS.
#
# The lists, each with the argument it concerns:
#   SQL_TEXT        functions whose contract is to run the caller's SQL (a
#                   query, a filter, a template): to be withheld from PUBLIC;
#   RAW             functions that place a name or keyword into SQL raw,
#                   although their contract is not SQL text: to be escaped;
#   C_HAND_QUOTING  C builders that double quotes by hand: to move to
#                   quote_literal_cstr.
# The lists only shrink: a finding on none of them fails, and an entry no
# pass finds any more fails as stale.
#
# WITHHELD FROM PUBLIC: every signature that runs its caller's SQL text
# (SQL_TEXT, per definition: an overload that runs none stays public), the
# functions WITHHELD_BY_RULING names, and every function that calls one
# of those (it would fail for every role but the owner).  For each:
#   - every definition of it, in every file that makes one, is followed in
#     that file by REVOKE EXECUTE ON FUNCTION <signature> FROM PUBLIC (a
#     module that drops and re-creates a function resets its privileges);
#   - test/sql/plexaridb_tenant_isolation.sql names it between its
#     "withheld from PUBLIC: begin/end" markers, and names nothing else:
#     that test checks the installed catalog (PUBLIC and a tenant made by
#     pdb_grant_tenant_access execute none; the owner executes all).
# THE MANIFEST, sql/generated/sql_text_classes.tsv: every function with a
# text argument and what its text reaches (sql-text, sends, calls --
# withheld; cypher-text -- handed to the Cypher engine; not-run).
# Generated; SQLTR_WRITE=1 rewrites it, and a difference fails until it is
# rewritten and reviewed.
#
# The passes, over the definitions the extension installs (sql/extension
# 0*.sql, then sql/modules/**/*.sql; the last definition of a signature
# wins):
#   1. PL/pgSQL and SQL: an argument, or a variable assigned from one, in an
#      EXECUTE's command, in a format() %s slot (any slot inside a literal),
#      a concatenation there, or handed to an argument another function runs
#      as SQL (dblink, query_to_xml, ts_stat, or a function found here), to
#      a fixpoint;
#   2. C (src/engine, src/services, src/query, src/runtime): a
#      SQL-callable function's text argument reaching an SPI query string,
#      through assignments, StringInfo building and psprintf, and through
#      the helpers of every file, to a fixpoint;
#   3. lints: no C string literal (adjacent literals joined) leaves a
#      dollar-quote tag open, or holds a %s between a pair of tags; no C
#      builder outside C_HAND_QUOTING, and no PL/pgSQL, doubles quotes by
#      hand.
#
# KNOWN LIMITS: taint flows through :=, FOREACH ... IN ARRAY, a FOR over an
# unnest, SELECT ... INTO (an unnest of a tainted array included) and
# StringInfo building, flow-insensitively; a value read from a table is not
# the caller's text; a call named inside dynamic SQL text is not followed;
# text sent elsewhere (a remote server, a shell command run through
# dblink) is seen only where it reaches SQL.  Cypher text is not SQL text:
# the engine compiles it and allowed_operations checks it.
#
# SQLTR_DEBUG=1 prints the expression and the tainted variables behind each
# finding.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import os
import re
import sys

DEBUG = bool(os.environ.get("SQLTR_DEBUG"))

# Functions that run a caller's text as SQL by contract: name -> the
# argument and what it is.  Each is to be withheld from PUBLIC.
SQL_TEXT = {
    "apoc_do_case": "the conditions' queries (a jsonb list of SQL)",
    "apoc_do_when": "ifQuery / elseQuery (SQL)",
    "apoc_periodic_commit": "the statement",
    "apoc_periodic_iterate": "the iterate and action statements",
    "pdb_approx_count_distinct": "p_query",
    "pdb_approx_percentile": "p_query; p_column is an expression",
    "pdb_approx_top_k": "p_query; p_column is an expression",
    "pdb_bulk_execute": "the statements",
    "pdb_bulk_execute_text": "the statements",
    "pdb_call_in_transactions": "p_sql_template",
    "pdb_create_graph_view": "p_query",
    "pdb_define_function": "the function body",
    "pdb_delete_nodes_limited": "p_filter and p_order_by (SQL clauses)",
    "pdb_downsample_lttb": "p_query",
    "pdb_downsample_minmax": "p_query",
    "pdb_explain_analyze_query": "p_query (EXPLAIN ANALYZE runs it)",
    "pdb_explain_columns": "p_query (EXPLAIN)",
    "pdb_explain_json": "p_query (EXPLAIN)",
    "pdb_explain_log_query": "p_query (EXPLAIN)",
    "pdb_explain_query": "p_query (EXPLAIN)",
    "pdb_explain_readable": "p_query (EXPLAIN)",
    "pdb_explain_warnings": "p_query (EXPLAIN)",
    "pdb_export_csv": "p_query (COPY ... TO)",
    "pdb_gds_graph_project": "the configuration's node and edge filters (SQL predicates)",
    "pdb_graph_bulk_load": "edges_query and nodes_query",
    "pdb_graph_project": "node_filter and edge_filter (SQL predicates)",
    "pdb_histogram": "p_query; p_column is an expression",
    "pdb_import_edges_from_query": "p_query",
    "pdb_import_nodes_from_query": "p_query",
    "pdb_load_csv_batched": "p_options->>'sql_template'",
    "pdb_mandatory_match": "p_query",
    "pdb_paginate": "p_query",
    "pdb_paginate_cursor": "p_query",
    "pdb_plan_bottleneck": "p_query (EXPLAIN)",
    "pdb_plan_columns": "p_query (EXPLAIN)",
    "pdb_plan_details": "p_query (EXPLAIN)",
    "pdb_plan_index_usage": "p_query (EXPLAIN)",
    "pdb_plan_with_percentages": "p_query (EXPLAIN)",
    "pdb_profile_query": "p_query (EXPLAIN)",
    "pdb_query_columns": "p_query",
    "pdb_query_cost": "p_query (EXPLAIN)",
    "pdb_query_estimate": "p_query (EXPLAIN)",
    "pdb_query_explain": "p_query (EXPLAIN ANALYZE runs it)",
    "pdb_query_indexes_used": "p_query (EXPLAIN)",
    "pdb_query_profile": "p_query (EXPLAIN)",
    "pdb_rename_property": "p_where (a WHERE predicate)",
    "pdb_sort_with_nulls": "p_query",
    "pdb_stats_summary": "p_query; p_column is an expression",
    "pdb_write_with_stats": "p_sql",
}

# Functions that put a caller's name or keyword into SQL unescaped, although
# their contract is not SQL text: name -> the argument.  Each is to be
# escaped.
RAW = {
}

# Functions withheld from PUBLIC by ruling although no pass sees SQL text
# run: name -> why.
WITHHELD_BY_RULING = {
    "pdb_federated_import": "sends the caller's Cypher to a remote server through pdb_federated_query",
    "pdb_federated_query": "sends the caller's Cypher to a remote server through the http extension",
}

# C functions that double quotes by hand to build a SQL literal: safe only
# while standard_conforming_strings is on, which a session may turn off.
# Each is to move to quote_literal_cstr.
C_HAND_QUOTING = {
}

# Reviewed: flagged by a pass, escaped in a way it cannot see.
EXCEPTIONS = {
}

RUNNERS = {**SQL_TEXT, **RAW}

TEXTLIKE = re.compile(r"\b(text|varchar|character varying|name|json|jsonb|char|bpchar|character)\b",
                      re.I)
SANITISERS = ("quote_ident", "quote_literal", "quote_nullable", "pdb_sql_keyword",
              "pdb_sql_keyword_list", "pdb_sql_identifier_list", "md5", "length",
              "char_length", "octet_length", "array_length", "cardinality", "count",
              "to_regclass", "format_type", "jsonb_typeof", "json_typeof",
              "jsonb_array_length", "exists", "pg_typeof", "nextval")
NONTEXT = (r"(?:int|integer|int2|int4|int8|bigint|smallint|numeric|decimal|real|float4|float8|"
           r"float|double\s+precision|boolean|bool|oid|regclass|regtype|regproc|regprocedure|"
           r"date|timestamp|timestamptz|interval|uuid)(?:\s*\[\s*\])?\b")
# PostgreSQL's own functions that run SQL text given to them: name -> the
# positions (1-based) that are SQL.
BUILTIN = {"query_to_xml": {1}, "query_to_xmlschema": {1}, "query_to_xml_and_xmlschema": {1},
           "ts_stat": {1}, "dblink": {1, 2}, "dblink_exec": {1, 2}, "dblink_open": {2, 3},
           "dblink_send_query": {2}}
KEYWORDS = {"select", "from", "where", "and", "or", "not", "null", "is", "in", "as", "then",
            "else", "end", "case", "when", "true", "false", "loop", "into", "using", "like",
            "ilike", "between", "array", "distinct", "on", "join", "left", "right", "inner",
            "outer", "order", "by", "group", "having", "limit", "offset", "asc", "desc", "nulls",
            "first", "last", "execute", "perform", "return", "query", "if", "elsif", "begin",
            "declare", "exception", "raise", "notice", "found", "record", "row", "new", "old",
            "lateral", "union", "all", "any", "some", "with", "values", "set", "update",
            "delete", "insert", "returning", "cast", "exists", "for", "foreach", "while",
            "slice", "strict", "isnull", "notnull", "ordinality"}

bad = []


# --------------------------------------------------------------------------
# the extension's SQL: definitions, masked
# --------------------------------------------------------------------------
def mask(s):
    """s, the same length, with every literal's, quoted name's and
    dollar-quote's contents and every comment blanked."""
    out, i, n = list(s), 0, len(s)

    def blank(a, b):
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "
    while i < n:
        if s.startswith("--", i):
            j = s.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
            continue
        if s.startswith("/*", i):
            j = s.find("*/", i + 2)
            j = n if j < 0 else j + 2
            blank(i, j)
            i = j
            continue
        c = s[i]
        if c == "'":
            esc = i > 0 and s[i - 1] in "eE" and (i < 2 or not (s[i - 2].isalnum() or s[i - 2] == "_"))
            j = i + 1
            while j < n:
                if esc and s[j] == "\\":
                    j += 2
                    continue
                if s[j] == "'" and s[j + 1:j + 2] == "'":
                    j += 2
                    continue
                if s[j] == "'":
                    break
                j += 1
            blank(i + 1, j)
            i = j + 1
            continue
        if c == '"':
            j = s.find('"', i + 1)
            j = n if j < 0 else j
            blank(i + 1, j)
            i = j + 1
            continue
        m = re.match(r"\$([A-Za-z_][A-Za-z0-9_]*)?\$", s[i:])
        if m and not (i > 0 and (s[i - 1].isalnum() or s[i - 1] == "_")):
            tag = m.group(0)
            j = s.find(tag, i + len(tag))
            j = n if j < 0 else j
            blank(i + len(tag), j)
            i = j + len(tag)
            continue
        i += 1
    return "".join(out)


def statement_end(text, start):
    i, n, body = start, len(text), ""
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


def close_paren(m, start):
    """The index just past the group whose '(' is at start (masked text)."""
    depth = 0
    for i in range(start, len(m)):
        if m[i] == "(":
            depth += 1
        elif m[i] == ")":
            depth -= 1
            if depth == 0:
                return i + 1
    return len(m)


def split_args(m, a, b):
    """Top-level comma-separated ranges of masked text m[a:b]."""
    out, depth, cur = [], 0, a
    for i in range(a, b):
        if m[i] in "([":
            depth += 1
        elif m[i] in ")]":
            depth -= 1
        elif m[i] == "," and depth == 0:
            out.append((cur, i))
            cur = i + 1
    if m[cur:b].strip():
        out.append((cur, b))
    return out


def params(sig):
    ms = mask(sig)
    out = []
    for k, (a, b) in enumerate(split_args(ms, 0, len(ms))):
        if re.match(r"\s*OUT\b", ms[a:b], re.I):
            continue
        p = re.sub(r"\bDEFAULT\b.*|:=.*|=.*", "", ms[a:b], flags=re.I | re.S)
        toks = [t for t in p.split() if t.upper() not in ("IN", "OUT", "INOUT", "VARIADIC")]
        typ = " ".join(toks[1:]) if len(toks) >= 2 else " ".join(toks)
        nm = toks[0].strip('"').lower() if len(toks) >= 2 else None
        out.append((len(out) + 1, nm, typ.lower()))
    return out


HEAD = re.compile(r"CREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+(?:plexaridb\.)?"
                  r"(\"?[A-Za-z_][A-Za-z0-9_]*\"?)\s*\(", re.I)
files = sorted(glob.glob("sql/extension/0*.sql")) + \
    sorted(glob.glob("sql/modules/**/*.sql", recursive=True))
live = {}       # (name, arg types) -> definition; the last one wins
every = []      # every definition, overridden ones included
for f in files:
    text = open(f).read()
    for m in HEAD.finditer(text):
        i, depth = m.end(), 1
        while i < len(text) and depth:
            depth += {"(": 1, ")": -1}.get(text[i], 0)
            i += 1
        sig = text[m.end():i - 1]
        end, body = statement_end(text, i)
        stmt = text[m.start():end]
        bare = stmt.replace(body, " ") if body else stmt
        lang = re.search(r"\bLANGUAGE\s+'?(\w+)'?", bare, re.I)
        sym = re.search(r"\bAS\s+'(?:MODULE_PATHNAME|\$libdir/plexaridb)'\s*,\s*'(\w+)'", bare, re.I)
        ps = params(sig)
        name = m.group(1).strip('"').lower()
        key = (name, tuple(re.sub(r"\s+", " ", t) for _, _, t in ps))
        ret = re.search(r"\bRETURNS\s+(SETOF\s+)?([\w ]+?)(\s*\[\s*\])?\s*(?:LANGUAGE|AS|SET|IMMUTABLE|STABLE|"
                        r"VOLATILE|STRICT|PARALLEL|SECURITY|CALLED|RETURNS|COST|$)", bare, re.I)
        textret = bool(ret and not ret.group(1) and re.fullmatch(r"text|varchar|character varying|name",
                                                                 ret.group(2).strip(), re.I))
        scalar = bool(ret and not ret.group(1) and not ret.group(3) and re.fullmatch(
            r"int|integer|int2|int4|int8|bigint|smallint|numeric|real|float4|float8|double precision|"
            r"boolean|bool|oid|void", ret.group(2).strip(), re.I))
        every.append(dict(name=name, file=f, start=m.start(), end=end, params=ps))
        live[key] = dict(name=name, file=f, line=text.count("\n", 0, m.start()) + 1, textret=textret, scalar=scalar,
                         lang=(lang.group(1).lower() if lang else "sql"), params=ps,
                         body=body, masked=mask(body), csym=sym.group(1) if sym else None)
defs = list(live.values())
defined = {d["name"] for d in defs}
# the extension's functions that return a number or a boolean, every overload
scalar_funcs = {n for n in defined if all(d["scalar"] for d in defs if d["name"] == n)}


# --------------------------------------------------------------------------
# PL/pgSQL / SQL taint
# --------------------------------------------------------------------------
def literal_text(orig, msk):
    """The text of a spec made only of literals (adjacent ones joined), or None."""
    if re.sub(r"[\s'Ee]|\$\w*\$", "", msk):
        return None
    parts = re.findall(r"(?:[Ee])?'((?:[^']|'')*)'|\$(\w*)\$(.*?)\$\2\$", orig, re.S)
    if not parts:
        return None
    return "".join(a.replace("''", "'") if a or not c else c for a, _, c in parts)


escapers = set()    # the extension's functions whose text result is escaped


def conversions(spec):
    """format()'s conversions in spec: (argument index, kind, inside a
    quoted literal or a dollar-quote of the SQL text the spec builds)."""
    out, pos, i, n, quote = [], 0, 0, len(spec), None
    while i < n:
        c = spec[i]
        if quote == "'":
            if c == "'" and spec[i + 1:i + 2] == "'":
                i += 2
                continue
            if c == "'":
                quote = None
                i += 1
                continue
        elif quote:
            if spec.startswith(quote, i):
                i += len(quote)
                quote = None
                continue
        else:
            if c == "'":
                quote = "'"
                i += 1
                continue
            d = re.match(r"\$[A-Za-z_]*\$", spec[i:])
            if d:
                quote = d.group(0)
                i += len(quote)
                continue
        x = re.match(r"%(?:(\d+)\$)?-?(\*)?\d*([sIL%])", spec[i:]) if c == "%" else None
        if x:
            num, star, kind = x.groups()
            if kind != "%":
                if star:
                    pos += 1
                idx = int(num) if num else pos + 1
                if not num:
                    pos += 1
                out.append((idx, kind, quote is not None))
            i += x.end()
            continue
        i += 1
    return out


def killed_ranges(orig, m, a, b):
    """Ranges inside [a, b) whose variables do not reach SQL text raw, as
    (start, end, quoting): a quoting kill does not hold inside a literal."""
    kill, inlit = [], []
    seg = m[a:b]
    for x in re.finditer(r"\b([A-Za-z_]\w*)\s*\(", seg):
        fn = x.group(1).lower()
        if fn in SANITISERS or fn in escapers or fn in scalar_funcs:
            kill.append((a + x.start(), close_paren(m, a + x.end() - 1),
                         fn not in scalar_funcs and fn not in ("length", "char_length", "octet_length",
                                                               "array_length", "cardinality", "count",
                                                               "exists", "jsonb_typeof", "json_typeof",
                                                               "jsonb_array_length", "md5", "nextval")))
    # casts to a non-text type
    for x in re.finditer(r"[\w.$]+(?:\s*->>?\s*(?:'[^']*'|\w+))*(?:\s*\[[^\]]*\])?\s*::\s*%s" % NONTEXT,
                         seg, re.I):
        kill.append((a + x.start(), a + x.end(), False))
    for x in re.finditer(r"\)\s*(?:\[[^\]]*\]\s*)?::\s*%s" % NONTEXT, seg, re.I):
        depth, k = 0, a + x.start()
        while k >= a:
            if m[k] == ")":
                depth += 1
            elif m[k] == "(":
                depth -= 1
                if depth == 0:
                    break
            k -= 1
        kill.append((max(k, a), a + x.end(), False))
    # an object's keys come back only as keys, never through a lookup
    for x in re.finditer(r"\b(?:jsonb|json)_build_object\s*\(", seg, re.I):
        o = a + x.end() - 1
        for k, rng in enumerate(split_args(m, o + 1, close_paren(m, o) - 1)):
            if k % 2 == 0:
                kill.append((rng[0], rng[1], False))
    # a lookup's key does not reach its value
    for x in re.finditer(r"(?:->>?|#>>?)\s*((?:[A-Za-z_]\w*|\$\d+)(?:\s*\[[^\]]*\])?)(?![\w(])", seg):
        kill.append((a + x.start(1), a + x.end(1), False))
    # a CASE's conditions and a comparison's operands never reach the text
    for x in re.finditer(r"\bWHEN\b(.*?)\bTHEN\b", seg, re.I | re.S):
        kill.append((a + x.start(), a + x.end(), False))
    for x in re.finditer(r"[\w.$\]\)]+\s*(?:=(?![>])|<>|!=|<=|>=|<(?![<])|>|\bIS\s+(?:NOT\s+)?(?:NULL|"
                         r"DISTINCT\s+FROM)\b|\bI?LIKE\b|~\*?|\?[|&]?)\s*[\w.$'(]*", seg, re.I):
        if ":=" in x.group(0):
            continue
        kill.append((a + x.start(), a + x.end(), False))
    # format(): only a %s slot is raw, and any slot inside a literal of the
    # SQL text it builds (quoting there quotes nothing)
    for x in re.finditer(r"\bformat\s*\(", seg, re.I):
        s = a + x.end() - 1
        e = close_paren(m, s)
        args = split_args(m, s + 1, e - 1)
        if not args:
            continue
        spec = literal_text(orig[args[0][0]:args[0][1]], m[args[0][0]:args[0][1]])
        if spec is None:
            continue
        used = {}
        for idx, kind, lit in conversions(spec):
            used.setdefault(idx, set()).add("lit" if lit else kind)
        for k, rng in enumerate(args[1:], 1):
            kinds = used.get(k, set())
            if "lit" in kinds:
                inlit.append(rng)
            elif "s" not in kinds:
                kill.append((rng[0], rng[1], True))
    return kill, inlit


def raw_refs(orig, m, a, b, tainted):
    kill, inlit = killed_ranges(orig, m, a, b)
    hits = []
    for x in re.finditer(r"(?<![\w.$])(\$\d+|[A-Za-z_]\w*)\b(?!\s*\()", m[a:b]):
        name = x.group(1).lower()
        if name not in tainted:
            continue
        p = a + x.start()
        in_lit = any(s <= p < e for s, e in inlit)
        if any(s <= p < e and not (quoting and in_lit) for s, e, quoting in kill):
            continue
        hits.append(name)
    return hits


def statements(m):
    out, depth, cur = [], 0, 0
    for i, c in enumerate(m):
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        elif c == ";" and depth <= 0:
            out.append((cur, i))
            cur, depth = i + 1, 0
    out.append((cur, len(m)))
    return out


reach = {}      # function name -> {1-based positions and names it runs as SQL}
evidence = {}   # function name -> (where, why)


def runner_positions(callee):
    if callee in BUILTIN:
        return BUILTIN[callee]
    return reach.get(callee, set())


ANCHORED = re.compile(r"\^(?:\[[^\]'\s\\.;]*\][*+?]?|\{\d+(?:,\d*)?\}|[A-Za-z0-9_])*\$\Z")


def validated(d):
    """Variables an IF ... THEN RAISE holds to a list of literals or an
    anchored pattern of name characters."""
    orig, m = d["body"], d["masked"]
    out = set()
    for x in re.finditer(r"\bIF\b(.*?)\bTHEN\s+RAISE\s+EXCEPTION\b", m, re.I | re.S):
        a = x.start(1)
        cond = x.group(1)
        for y in re.finditer(r"(?:\b(?:lower|upper|btrim|trim)\s*\(\s*)?\b([A-Za-z_]\w*)\)?\s*"
                             r"(?:NOT\s+IN\s*\(([^()]*)\)|<>\s*ALL\s*\(\s*ARRAY\s*\[([^\]]*)\]\s*\))",
                             cond, re.I):
            lst = y.group(2) if y.group(2) is not None else y.group(3)
            if re.fullmatch(r"(?:\s*'\s*'\s*,)*\s*'\s*'\s*", lst):
                out.add(y.group(1).lower())
        for y in re.finditer(r"\b([A-Za-z_]\w*)\s*!~\*?\s*'", cond):
            lit_start = a + y.end() - 1
            lit_end = m.find("'", lit_start + 1)
            pat = orig[lit_start + 1:lit_end]
            if ANCHORED.match(pat):
                out.add(y.group(1).lower())
    return out


def declared_scalar(d):
    """Variables declared with a number, boolean or date type."""
    m = d["masked"]
    head = re.split(r"\bBEGIN\b", m, maxsplit=1, flags=re.I)[0]
    return {x.group(1).lower() for x in re.finditer(r"(?:^|;|\bDECLARE\b)\s*([A-Za-z_]\w*)\s+(?:CONSTANT\s+)?%s"
                                                     % NONTEXT, head, re.I)}


def taint(d, seeds):
    orig, m = d["body"], d["masked"]
    clean = d.setdefault("validated", validated(d) | declared_scalar(d))
    t = set(seeds) - clean
    stmts = statements(m)
    changed = True
    while changed:
        changed = False
        for a, b in stmts:
            st = m[a:b]
            for x in re.finditer(r"\b([A-Za-z_]\w*)(?:\s*\[[^\]]*\])?\s*:=", st):
                v = x.group(1).lower()
                if v not in t and v not in clean and raw_refs(orig, m, a + x.end(), b, t):
                    t.add(v)
                    changed = True
            for x in re.finditer(r"\bFOREACH\s+(\w+)\s+(?:SLICE\s+\d+\s+)?IN\s+ARRAY\b(.*?)\bLOOP\b",
                                 st, re.I | re.S):
                v = x.group(1).lower()
                if v not in t and v not in clean and raw_refs(orig, m, a + x.start(2), a + x.end(2), t):
                    t.add(v)
                    changed = True
            for x in re.finditer(r"\bFOR\s+(\w+)\s+IN\s+SELECT\b(.*?)\bLOOP\b", st, re.I | re.S):
                v = x.group(1).lower()
                if v not in t and v not in clean and re.search(r"\bunnest\s*\(", x.group(2), re.I) and \
                        raw_refs(orig, m, a + x.start(2), a + x.end(2), t):
                    t.add(v)
                    changed = True
            x = re.search(r"\bSELECT\b(.*?)\bINTO\s+(?:STRICT\s+)?([A-Za-z_]\w*)\b(.*)$", st, re.I | re.S)
            if x and x.group(2).lower() not in t and x.group(2).lower() not in clean:
                local = set(t)
                for u in re.finditer(r"\bunnest\s*\(", x.group(3), re.I):
                    s0 = a + x.start(3) + u.end() - 1
                    e0 = close_paren(m, s0)
                    if not raw_refs(orig, m, s0, e0, t):
                        continue
                    al = re.match(r"\s*(?:WITH\s+ORDINALITY\s+)?(?:AS\s+)?([A-Za-z_]\w*)(?:\s*\(\s*(\w+))?",
                                  m[e0:b], re.I)
                    if al and al.group(1).lower() not in KEYWORDS:
                        local.add(al.group(1).lower())
                        if al.group(2):
                            local.add(al.group(2).lower())
                if raw_refs(orig, m, a + x.start(1), a + x.end(1), local):
                    t.add(x.group(2).lower())
                    changed = True
    return t, stmts


def returns_raw(d, seeds):
    t, stmts = taint(d, seeds)
    orig, m = d["body"], d["masked"]
    if d["lang"] == "sql":
        return bool(raw_refs(orig, m, 0, len(m), t))
    for a, b in stmts:
        x = re.match(r"\s*(?:(?:BEGIN|THEN|ELSE|LOOP)\s+)*RETURN\b(?!\s+(?:QUERY|NEXT)\b)", m[a:b], re.I)
        if x and raw_refs(orig, m, a + x.end(), b, t):
            return True
    return False


def analyse(d, seeds, positions=None, lang="SQL"):
    """Why the seeds reach SQL (or, with lang Cypher, the Cypher engine) raw
    in d's body, or None."""
    positions = positions or runner_positions
    orig, m = d["body"], d["masked"]
    t, stmts = taint(d, seeds)
    for a, b in stmts:
        st = m[a:b]
        for x in re.finditer(r"\bEXECUTE\b(?!\s+(?:FUNCTION|PROCEDURE)\b)", st if lang == "SQL" else "", re.I):
            s = a + x.end()
            stop = re.search(r"\b(?:INTO|USING|LOOP)\b", m[s:b], re.I)
            e = s + stop.start() if stop else b
            hits = raw_refs(orig, m, s, e, t)
            if hits:
                why = f"EXECUTE takes {hits[0]} raw"
                if DEBUG:
                    why += "  <<" + " ".join(orig[s:e].split())[:240] + ">> taint=" + ",".join(sorted(t))
                return why
        for x in re.finditer(r"\b([a-z_][a-z0-9_]*)\s*\(", st, re.I):
            callee = x.group(1).lower()
            if callee == d["name"]:
                continue
            pos = positions(callee)
            if not pos:
                continue
            e = close_paren(m, a + x.end() - 1)
            for k, (s, e2) in enumerate(split_args(m, a + x.end(), e - 1), 1):
                named = re.match(r"\s*([A-Za-z_]\w*)\s*(?:=>|:=)", m[s:e2])
                which = named.group(1).lower() if named else k
                if which not in pos:
                    continue
                hits = raw_refs(orig, m, s + (named.end() if named else 0), e2, t)
                if hits:
                    return f"hands {hits[0]} to {callee}, which runs it as {lang}"
    return None


# --------------------------------------------------------------------------
# C
# --------------------------------------------------------------------------
def strip_c(code):
    code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), code, flags=re.S)
    return re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), code)


def c_functions(src):
    out = {}
    for m in re.finditer(r"^(?:static\s+)?(?:inline\s+)?[A-Za-z_][\w\s\*]*?\b([a-z_][a-z0-9_]*)\s*"
                         r"\(([^;{]*?)\)\s*\n\{", src, re.M | re.S):
        i, depth = m.end(), 1
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        out[m.group(1)] = (src.count("\n", 0, m.start()) + 1, m.group(2), src[m.end():i])
    return out


def c_split(s):
    out, depth, cur, q, i = [], 0, "", None, 0
    while i < len(s):
        ch = s[i]
        if q:
            cur += ch
            if ch == "\\":
                cur += s[i + 1:i + 2]
                i += 2
                continue
            if ch == q:
                q = None
            i += 1
            continue
        if ch in "\"'":
            q = ch
        elif ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif ch == "," and depth == 0:
            out.append(cur)
            cur = ""
            i += 1
            continue
        cur += ch
        i += 1
    if cur.strip():
        out.append(cur)
    return out


def c_close(s, open_at):
    depth, q, i = 0, None, open_at
    while i < len(s):
        ch = s[i]
        if q:
            if ch == "\\":
                i += 2
                continue
            if ch == q:
                q = None
        elif ch in "\"'":
            q = ch
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return len(s)


def c_args(body, open_at):
    return c_split(body[open_at + 1:c_close(body, open_at)])


C_SINKS = re.compile(r"\b(SPI_execute|SPI_exec|SPI_prepare|SPI_prepare_cursor|SPI_prepare_params|"
                     r"SPI_execute_with_args|SPI_execute_extended|SPI_cursor_parse_open)\s*\(")
C_SAFE = re.compile(r"\b(quote_literal_cstr|quote_literal_cstr_safe|quote_identifier|quote_literal|"
                    r"LookupFuncName|"
                    r"strlen|pg_strcasecmp|strcmp|strncmp|pg_strncasecmp|atoi|strtol|"
                    r"pg_strtoint32|pg_strtoint64)\s*\(")


def c_taints(expr, t, src_re):
    e = expr
    while True:
        m = C_SAFE.search(e)
        if not m:
            break
        e = e[:m.start()] + " 0" + e[c_close(e, m.end() - 1) + 1:]
    e = re.sub(r'"(?:[^"\\]|\\.)*"', '""', e)
    if src_re and src_re.search(e):
        return True
    return any(re.search(r"(?<![\w.>])%s\b" % re.escape(v), e) for v in t)


def fmt_text_args(a, fmt_i, t, src_re):
    fmt = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', a[fmt_i])) if fmt_i < len(a) else ""
    slots = re.findall(r"%[-+ #0-9.*]*(l{0,2}[a-zA-Z])", fmt.replace("%%", ""))
    return any(s == "s" and fmt_i + 1 + i < len(a) and c_taints(a[fmt_i + 1 + i], t, src_re)
               for i, s in enumerate(slots))


# Reviewed C validators: after the call, the argument holds only the
# characters named.
C_VALIDATORS = {
    "validate_subgraph_name": "letters, digits and underscore, 1-43 characters, lowered in place (subgraph.c)",
    "validate_mapped_action": "one of five fixed action names (mapped_graph_owner.c)",
}


def c_analyse(body, seeds, src_re, summaries):
    clean = {re.sub(r"\W", "", a[0]) for v in C_VALIDATORS
             for m in re.finditer(r"\b%s\s*\(" % v, body) for a in [c_args(body, m.end() - 1)] if a}
    t = set(seeds) - clean
    changed = True
    while changed:
        changed = False
        for m in re.finditer(r"\b([A-Za-z_]\w*)\s*(?:\.\s*data)?\s*=\s*([^;=][^;]*);", body):
            v = m.group(1)
            if v in t or v in clean:
                continue
            rhs = m.group(2)
            ps = re.match(r"\s*psprintf\s*\(", rhs)
            hit = fmt_text_args(c_args(rhs, ps.end() - 1), 0, t, src_re) if ps else c_taints(rhs, t, src_re)
            if hit:
                t.add(v)
                changed = True
        for m in re.finditer(r"\b(appendStringInfo(?:String)?|appendBinaryStringInfo|snprintf)\s*\(", body):
            a = c_args(body, m.end() - 1)
            buf = re.sub(r"[&\s]", "", a[0]) if a else ""
            if not buf or buf in t or len(a) < 2:
                continue
            fn = m.group(1)
            if fn == "appendStringInfo":
                hit = fmt_text_args(a, 1, t, src_re)
            elif fn == "snprintf":
                hit = fmt_text_args(a, 2, t, src_re)
            else:
                hit = c_taints(a[1], t, src_re)
            if hit:
                t.add(buf)
                changed = True
    for m in C_SINKS.finditer(body):
        a = c_args(body, m.end() - 1)
        q = a[1] if m.group(1) == "SPI_cursor_parse_open" and len(a) > 1 else (a[0] if a else "")
        if c_taints(q, t, src_re):
            return f"{m.group(1)} takes caller text in its query"
    for name, positions in summaries.items():
        for m in re.finditer(r"(?<![\w.>])%s\s*\(" % name, body):
            a = c_args(body, m.end() - 1)
            for k in positions:
                if k < len(a) and c_taints(a[k], t, src_re):
                    return f"hands caller text to {name}, which reaches an SPI query"
    return None


# Entry points of the engine: their text is Cypher, compiled and checked by
# the engine, not SQL text.
ENGINE_ENTRIES = {"cypher_exec_statement", "pdb_cypher_guts", "pdb_cypher_profile_guts"}

cfiles = [f for d in ("src/engine", "src/services", "src/query", "src/runtime")
          for f in sorted(glob.glob(f"{d}/**/*.c", recursive=True))]
allf = {}
for f in cfiles:
    src = strip_c(open(f, errors="replace").read())
    for name, (line, plist, body) in c_functions(src).items():
        pn = []
        for p in c_split(plist):
            mm = re.search(r"([A-Za-z_]\w*)\s*(?:\[\s*\])?\s*$", p.strip())
            textlike = re.search(r"\bchar\s*\*|\btext\s*\*|\bJsonb\s*\*|\bStringInfo\b", p) \
                and not re.search(r"\*\s*\*\s*\*", p)
            pn.append(mm.group(1) if mm and textlike else None)
        allf[(f, name)] = (line, pn, body, "PG_FUNCTION_ARGS" in plist)
summ = {}
changed = True
while changed:
    changed = False
    for (f, name), (line, pn, body, fmgr) in allf.items():
        if fmgr or name in ENGINE_ENTRIES:
            continue
        have = set(summ.get(name, set()))
        others = {n: s for n, s in summ.items() if n != name and s}
        for k, p in enumerate(pn):
            if p and k not in have and c_analyse(body, {p}, None, others):
                have.add(k)
        if have != summ.get(name, set()):
            summ[name] = have
            changed = True
csumm = {n: s for n, s in summ.items() if s}
cfound = {}     # C symbol -> (where, positions, why)
for (f, name), (line, pn, body, fmgr) in sorted(allf.items()):
    if not fmgr or name in ENGINE_ENTRIES:
        continue
    pos, why = set(), None
    for n in sorted(set(int(x) for x in re.findall(
            r"PG_GETARG_(?:TEXT_PP|TEXT_P|CSTRING|JSONB_P|JSONB_PP|VARCHAR_PP|NAME|ARRAYTYPE_P)\s*\(\s*(\d+)\s*\)",
            body))):
        w = c_analyse(body, set(), re.compile(r"PG_GETARG_\w+\s*\(\s*%d\s*\)" % n), csumm)
        if w:
            pos.add(n + 1)
            why = why or w
    if pos:
        cfound[name] = (f"{f}:{line}", pos, why)

# --------------------------------------------------------------------------
# the fixpoint over SQL functions, C functions as runners included
# --------------------------------------------------------------------------
for d in defs:
    if d["csym"] and d["csym"] in cfound:
        where, pos, why = cfound[d["csym"]]
        reach.setdefault(d["name"], set()).update(pos)
        for k, n, _ in d["params"]:
            if k in pos and n:
                reach[d["name"]].add(n)
        evidence.setdefault(d["name"], (where, why))
changed = True
while changed:
    changed = False
    for d in defs:
        if d["csym"] or not d["body"] or d["name"] in escapers or not d["textret"]:
            continue
        seeds = set()
        for k, n, typ in d["params"]:
            if TEXTLIKE.search(typ):
                seeds |= {f"${k}"} | ({n} if n else set())
        if seeds and not returns_raw(d, seeds):
            if all(not (o["name"] == d["name"] and o is not d and (o["csym"] or not o["textret"]
                   or returns_raw(o, {f"${k}" for k, _, ty in o["params"] if TEXTLIKE.search(ty)} |
                                  {n for _, n, ty in o["params"] if n and TEXTLIKE.search(ty)})))
                   for o in defs):
                escapers.add(d["name"])
                changed = True
changed = True
while changed:
    changed = False
    for d in defs:
        if d["csym"] or not d["body"]:
            continue
        for k, n, typ in d["params"]:
            if not TEXTLIKE.search(typ) or k in reach.get(d["name"], set()):
                continue
            why = analyse(d, {f"${k}"} | ({n} if n else set()))
            if why:
                reach.setdefault(d["name"], set()).update({k} | ({n} if n else set()))
                evidence.setdefault(d["name"], (f"{d['file']}:{d['line']}", why))
                changed = True

# --------------------------------------------------------------------------
# per definition: where its text goes; the Cypher pass; what is withheld
# --------------------------------------------------------------------------
TYPE_ALIASES = {"int": "integer", "int4": "integer", "int8": "bigint", "int2": "smallint",
                "float8": "double precision", "float4": "real", "float": "double precision",
                "bool": "boolean", "varchar": "character varying", "decimal": "numeric",
                "timestamptz": "timestamp with time zone", "char": "character"}


def norm_type(t):
    t = re.sub(r"\s+", " ", t.strip().lower())
    arr = t.endswith("[]")
    base = t[:-2].strip() if arr else t
    base = TYPE_ALIASES.get(base, base)
    return base + ("[]" if arr else "")


def sig_of(name, params):
    return f"{name}({', '.join(norm_type(t) for _, _, t in params)})"


def text_seeds(d):
    out = set()
    for k, n, typ in d["params"]:
        if TEXTLIKE.search(typ):
            out |= {f"${k}"} | ({n} if n else set())
    return out


for d in defs:
    d["sig"] = sig_of(d["name"], d["params"])
    if d["csym"]:
        d["sql_why"] = cfound[d["csym"]][2] if d["csym"] in cfound else None
    else:
        seeds = text_seeds(d)
        d["sql_why"] = analyse(d, seeds) if seeds and d["body"] else None

# The engine's entry points take a statement first; a function that hands
# its caller's text to one runs Cypher, not SQL.
CYPHER_SINKS = {"pdb_cypher", "pdb_cypher_bolt", "pdb_cypher_bolt_packed", "pdb_cypher_profile", "pdb_cypher_explain"}
creach = {}
for d in defs:
    if d["name"] in CYPHER_SINKS and d["params"]:
        creach.setdefault(d["name"], set()).update({1} | ({d["params"][0][1]} if d["params"][0][1] else set()))


def cypher_positions(callee):
    return creach.get(callee, set())


changed = True
while changed:
    changed = False
    for d in defs:
        if d["csym"] or not d["body"]:
            continue
        for k, n, typ in d["params"]:
            if not TEXTLIKE.search(typ) or k in creach.get(d["name"], set()):
                continue
            if analyse(d, {f"${k}"} | ({n} if n else set()), cypher_positions, "Cypher"):
                creach.setdefault(d["name"], set()).update({k} | ({n} if n else set()))
                changed = True
for d in defs:
    if d["name"] in CYPHER_SINKS:
        d["cypher_why"] = "the engine compiles its statement"
    elif d["csym"] or not d["body"]:
        d["cypher_why"] = None
    else:
        seeds = text_seeds(d)
        d["cypher_why"] = analyse(d, seeds, cypher_positions, "Cypher") if seeds else None

# Withheld from PUBLIC: every signature that runs its caller's SQL text, the
# functions the ruling withholds by hand, and every function that calls a
# withheld one (it would fail for every role but the owner's).
withheld = {}   # signature -> (class, reason)
for d in defs:
    if d["name"] in SQL_TEXT and d["sql_why"]:
        withheld[d["sig"]] = ("sql-text", SQL_TEXT[d["name"]])
    elif d["name"] in WITHHELD_BY_RULING:
        withheld[d["sig"]] = ("sends", WITHHELD_BY_RULING[d["name"]])
changed = True
while changed:
    changed = False
    wnames = sorted({w.split("(")[0] for w in withheld})
    for d in defs:
        if d["sig"] in withheld or not d["body"]:
            continue
        for w in wnames:
            if w != d["name"] and re.search(r"(?<![\w.])%s\s*\(" % w, d["masked"]):
                withheld[d["sig"]] = ("calls", f"calls {w}, which is withheld")
                changed = True
                break
for name in sorted(WITHHELD_BY_RULING):
    if name not in defined:
        bad.append(f"WITHHELD_BY_RULING: {name} is no function of the extension's SQL")

# Each definition of a withheld signature, in every file that makes one, is
# followed in that file by its REVOKE ... FROM PUBLIC (a module that drops
# and re-creates a function resets its privileges).
REVOKE = re.compile(r"REVOKE\s+EXECUTE\s+ON\s+FUNCTION\s+(.*?)\s+FROM\s+PUBLIC\s*;", re.I | re.S)
revokes = {}    # file -> [(offset, signature)]
for f in files:
    text = open(f).read()
    for m in REVOKE.finditer(text):
        for one in re.finditer(r"(?:plexaridb\.)?(\w+)\s*\(([^)]*)\)", m.group(1)):
            types = [t for t in one.group(2).split(",") if t.strip()]
            revokes.setdefault(f, []).append(
                (m.start(), f"{one.group(1).lower()}({', '.join(norm_type(t) for t in types)})"))
for e in every:
    sg = sig_of(e["name"], e["params"])
    if sg not in withheld:
        continue
    if not any(off > e["start"] and rs == sg for off, rs in revokes.get(e["file"], [])):
        line = open(e["file"]).read().count("\n", 0, e["start"]) + 1
        bad.append(f"{e['file']}:{line}: {sg} is withheld ({withheld[sg][0]}: {withheld[sg][1]}); "
                   f"follow its definition with REVOKE EXECUTE ON FUNCTION {sg} FROM PUBLIC;")

# The regress test's catalog check names exactly the withheld signatures.
TEST = "test/sql/plexaridb_tenant_isolation.sql"
ttext = open(TEST).read()
tm = re.search(r"-- withheld from PUBLIC: begin\n(.*?)-- withheld from PUBLIC: end", ttext, re.S)
if not tm:
    bad.append(f"{TEST}: no '-- withheld from PUBLIC: begin' ... 'end' list")
else:
    listed = set()
    for x in re.finditer(r"'(\w+)\(([^)]*)\)'", tm.group(1)):
        types = [t for t in x.group(2).split(",") if t.strip()]
        listed.add(f"{x.group(1)}({', '.join(norm_type(t) for t in types)})")
    for sg in sorted(set(withheld) - listed):
        bad.append(f"{TEST}: the withheld list lacks {sg}")
    for sg in sorted(listed - set(withheld)):
        bad.append(f"{TEST}: the withheld list names {sg}, which is not withheld")

# The manifest: every function with a text argument, and what its text
# reaches.  Generated; a change to it is a change to review.
MANIFEST = "sql/generated/sql_text_classes.tsv"
rows = {}
for d in defs:
    if not any(TEXTLIKE.search(t) for _, _, t in d["params"]):
        continue
    if d["sig"] in withheld:
        cls, why = withheld[d["sig"]]
    elif d["cypher_why"]:
        cls, why = "cypher-text", d["cypher_why"]
    elif d["sql_why"]:
        cls, why = "raw", d["sql_why"]
    else:
        cls, why = "not-run", "-"
    rows[d["sig"]] = f"{d['sig']}\t{cls}\t{why}"
body = "".join(r + "\n" for _, r in sorted(rows.items()))
head = ("# Every function of the extension's with a text argument, and what that text reaches.\n"
        "# Generated by scripts/check-sql-text-runners.sh (SQLTR_WRITE=1 to rewrite); review a change.\n"
        "# sql-text: runs its caller's SQL, withheld from PUBLIC; sends: sends it elsewhere\n"
        "# (withheld by ruling); calls: calls a withheld function, withheld; cypher-text: hands it\n"
        "# to the Cypher engine; not-run: escaped, or never placed into a statement.\n")
manifest = head + body
if os.environ.get("SQLTR_WRITE"):
    open(MANIFEST, "w").write(manifest)
elif not os.path.exists(MANIFEST) or open(MANIFEST).read() != manifest:
    old = open(MANIFEST).read().splitlines() if os.path.exists(MANIFEST) else []
    new_l = manifest.splitlines()
    gone = [r for r in old if r not in set(new_l)][:10]
    came = [r for r in new_l if r not in set(old)][:10]
    bad.append(f"{MANIFEST} is out of date: rewrite it with SQLTR_WRITE=1 and review the change"
               + "".join(f"\n    - {r}" for r in gone) + "".join(f"\n    + {r}" for r in came))

# --------------------------------------------------------------------------
# verdicts
# --------------------------------------------------------------------------
for name, (where, why) in sorted(evidence.items()):
    if name in RUNNERS or name in EXCEPTIONS:
        continue
    bad.append(f"{where}: {name}: {why}: escape it (quote_ident / quote_literal / format %I %L / "
               "a bound parameter / a keyword allowlist)")
for name in sorted(RUNNERS):
    if name not in defined:
        bad.append(f"RUNNERS: {name} is no function of the extension's SQL")
    elif name not in evidence:
        bad.append(f"RUNNERS: {name} no longer puts caller text into SQL raw: drop the stale entry")
for name in sorted(EXCEPTIONS):
    if name not in evidence:
        bad.append(f"EXCEPTIONS: {name} is no longer flagged: drop the stale entry")
for name in sorted(set(SQL_TEXT) & set(RAW)):
    bad.append(f"RUNNERS: {name} is listed both as SQL text and as raw")

# lints
LIT = re.compile(r'"(?:[^"\\\n]|\\.)*"')
for f in cfiles:
    raw = open(f, errors="replace").read()
    code = strip_c(raw)
    pos = 0
    while True:
        m = LIT.search(code, pos)
        if not m:
            break
        start, parts, end = m.start(), [m.group(0)[1:-1]], m.end()
        while True:
            nxt = re.match(r'\s*("(?:[^"\\\n]|\\.)*")', code[end:])
            if not nxt:
                break
            parts.append(nxt.group(1)[1:-1])
            end += nxt.end()
        pos = end
        lit = "".join(parts)
        line = raw.count("\n", 0, start) + 1
        for tag in sorted(set(re.findall(r"\$[A-Za-z_]*\$", lit))):
            pieces = lit.split(tag)
            if len(pieces) % 2 == 0:
                bad.append(f"{f}:{line}: a string literal leaves the dollar-quote {tag} open "
                           "around a splice: bind the value, or quote it with quote_literal_cstr")
                break
            if any(re.search(r"%[-+ #0-9.*]*l{0,2}s", pieces[i]) for i in range(1, len(pieces), 2)):
                bad.append(f"{f}:{line}: a %s inside the dollar-quote {tag}: bind the value, "
                           "or quote it with quote_literal_cstr")
                break
hand = set()
for f in cfiles:
    src = strip_c(open(f, errors="replace").read())
    for name, (line, plist, body) in c_functions(src).items():
        for x in re.finditer(r"==\s*'\\''", body):
            near = body[x.end():x.end() + 160]
            if re.search(r"\"''\"|\*\s*\w+\s*\+\+\s*=\s*'\\''|appendStringInfoChar\s*\([^;]*'\\''\s*\)", near):
                hand.add(name)
                if name not in C_HAND_QUOTING:
                    bad.append(f"{f}:{line}: {name} doubles quotes by hand to build SQL: use "
                               "quote_literal_cstr (it does not depend on standard_conforming_strings)")
                break
for name in sorted(set(C_HAND_QUOTING) - hand):
    bad.append(f"C_HAND_QUOTING: {name} no longer doubles quotes by hand: drop the stale entry")
for d in defs:
    if re.search(r"replace\s*\([^;]*?'''',\s*''''''\s*\)", d["body"]):
        bad.append(f"{d['file']}:{d['line']}: {d['name']} doubles quotes by hand: use quote_literal "
                   "or format %L")

if bad:
    print("check-sql-text-runners: a caller's text may reach SQL unescaped:")
    print("\n".join("  " + b for b in bad))
    sys.exit(1)
print(f"check-sql-text-runners: {len(withheld)} signatures withheld from PUBLIC, each revoked "
      f"after every definition and listed in the catalog test; {len(rows)} functions with a text "
      f"argument classified in {MANIFEST}.")
print(f"check-sql-text-runners: {len(SQL_TEXT)} functions run caller SQL text and {len(RAW)} put "
      f"a caller name or keyword into SQL raw, {len(C_HAND_QUOTING)} C builder(s) quote by hand, "
      f"each listed; every other place caller text reaches SQL is escaped")
PY
