#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-restricted-procedures.sh -- a graph reader a restricted session may
# CALL reads as the caller and nothing else.
#
# THE CLASS
#
# In a session confined by row security or an identity switch, a Cypher
# CALL runs a procedure the scope gate admits.  The readers it admits
# (scope_rls_readers, cypher_func.c) are SQL functions that must read
# exactly what the same SQL call would read as the caller.  One that
# switched identity, wrote, read a table outside the graph's, read the
# store past its gate, kept graph data in the backend across calls, ran a
# definer-rights view or spliced argument text into SQL would answer the
# caller with more than its policies and privileges allow.
#
# THE RULE
#
# 1. scope_rls_readers is sorted, and each entry pins the number of its
#    overloads, which is the number of CREATE FUNCTIONs of the name in
#    sql/extension and sql/modules.
# 2. Each overload is C or SQL/PL/pgSQL, not SECURITY DEFINER, and sets
#    nothing but search_path.  A SQL body names only the graph relations
#    and calls only functions this rule admits in turn.
# 3. From each C entry symbol, the call graph through the extension's own
#    functions (any file under src/engine and src/query) reaches:
#    - no identity switch (SetUserIdAndSecContext, pdb_read_as_owner,
#      graphs_read) outside get_current_graph_id, which reads pdb_graphs
#      as the owner for the graph's id alone;
#    - no SPI call that may write (read_only false), and no SQL text that
#      writes (INSERT, UPDATE, DELETE, TRUNCATE, CREATE, DROP, ALTER) or
#      names a relation other than the graph's (GRAPH_RELATIONS);
#    - no format of SQL that splices a %s argument without quoting it
#      (quote_identifier / quote_literal*) unless the argument is a
#      constant or a quoting helper's result;
#    - the store only past its gate: through graphview_default (which
#      declines where the store may not answer), after
#      gs_refuse_under_row_security, or inside
#      if (!pdb_row_security_restricts() && ...) -- the predicate that
#      refuses a role row security restricts or that lacks a privilege;
#      the store layer's own functions are not entered otherwise;
#    - no backend holder of a class other than scratch, plan, constant,
#      config or store (check-algorithm-role-reads.sh's HOLDERS): nothing
#      keyed on a role, shared, or kept across calls.
# 4. Each entry has a Cypher CALL case in
#    test/sql/plexaridb_tenant_isolation.sql and the SQL call it is
#    compared with.
# 5. The gate admits the readers only through cypher_scope_admit_call,
#    which only call_function_sql calls: a CALL, never the bridge.
# 6. exec_call reads the user-procedure catalog (the lookup, the outputs
#    check) only behind !pdb_session_restricted(): a declared procedure
#    answers rows stored with it, which no scope reaches.
# CANDIDATES below are the readers examined: the list must be exactly the
# candidates that pass.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, subprocess, sys

root = sys.argv[1]
bad = []
notes = []


def tracked(*paths):
    out = subprocess.run(["git", "-C", root, "ls-files", *paths],
                         capture_output=True, text=True).stdout.split()
    return [p for p in out if os.path.exists(os.path.join(root, p))]


def read(p):
    return open(os.path.join(root, p), encoding="utf-8", errors="replace").read()


def strip_comments(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def functions(t):
    out = {}
    for m in re.finditer(r"^(?=[A-Za-z_])(static\s+)?(?:inline\s+)?[\w\s\*]+?\b(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        name = m.group(2)
        if name in ("if", "for", "while", "switch", "return"):
            continue
        i, d = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                d += 1
            elif t[j] == "}":
                d -= 1
                if d == 0:
                    out.setdefault(name, (bool(m.group(1)), t[i:j + 1]))
                    break
    return out


# The graph's relations: the store's sources, the views over them (security
# invoker), and the membership junctions.
GRAPH_RELATIONS = {"pdb_nodes", "pdb_edges", "pdb_edges_topology", "pdb_edge_payload",
                   "pdb_edges_undirected", "pdb_node_graphs", "pdb_edge_scope"}
# Readers that pass the code rule but are not admitted, with why.
NOT_CANDIDATES = {
    "pdb_pagerank_stream": "not yet reviewed for restricted sessions: until it declared its "
                           "row type a Cypher CALL could not run it for any role",
}
CANDIDATES = [
    "pdb_betweenness_centrality", "pdb_closeness_centrality",
    "pdb_clustering_coefficient",
    "pdb_connected_components", "pdb_global_clustering_coefficient",
    "pdb_hypergraph_degree", "pdb_node_triangle_count",
    "pdb_triangle_count", "pdb_triangle_count_typed",
]

CF = "src/query/cypher/cypher_func.c"
cf = read(CF)
m = re.search(r"scope_rls_readers\[\]\s*=\s*\{(.*?)\};", cf, re.S)
if not m:
    print("check-restricted-procedures: scope_rls_readers not found in " + CF)
    sys.exit(1)
listed = re.findall(r'\{\s*"(\w+)"\s*,\s*(\d+)\s*\}', m.group(1))
names = [n for n, _ in listed]
if names != sorted(names):
    bad.append(f"{CF}: scope_rls_readers is not sorted (bsearch)")

# ---- the C index ----------------------------------------------------------
SRC = [p for p in tracked("src/engine", "src/query") if p.endswith(".c")]
c_index = {}          # name -> list of (file, static, body)
for p in SRC:
    for name, (st, body) in functions(strip_comments(read(p))).items():
        c_index.setdefault(name, []).append((p, st, body))
raw_index = {}
for p in SRC:
    raw = read(p)
    for name, (st, body) in functions(re.sub(r"//[^\n]*", "", re.sub(
            r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), raw, flags=re.S))).items():
        raw_index.setdefault((p, name), body)

holders = read("scripts/check-algorithm-role-reads.sh")
bad_holders = set()
for line in holders.splitlines():
    mm = re.match(r'\s*"(src/[^"]+):(\w+)":\s*"(shared|keyed|catalog):', line)
    if mm:
        bad_holders.add((mm.group(1), mm.group(2)))

# Reviewed helpers, not followed: what each reads and why it is not the
# tenant's data.
REVIEWED_LEAVES = {
    "get_current_graph_id": "reads pdb_graphs as the owner for the current graph's id alone",
    "junction_fastpath_catalog": "reads pdb_graphs as the owner for whether only the default graph exists",
    "pdb_scope_join": "appends the membership junction's join for a constant alias and a graph id",
    "pdb_scope_clause": "appends the membership junction's predicate for a constant alias and a graph id",
    "algo_under_row_security": "the algorithms' row-security gate: reads the store only through the "
                               "caller's visibility object, over what its own policies admit, and "
                               "declines under a scope (graph_store_ensure_loaded); "
                               "check-store-row-security.sh pins it",
    "algo_view_under_row_security": "the same gate, giving the masked view of what the caller's own "
                                    "policies admit; check-store-row-security.sh pins it",
}
STORE_LAYER = re.compile(r"^src/engine/(csr|tam)/|^src/engine/storage/graphview\w*\.c$")
IDENTITY = re.compile(r"\b(SetUserIdAndSecContext|pdb_read_as_owner|graphs_read)\s*\(")
STORE_CALL = re.compile(r"\b(graph_store_\w+|pdb_tam_\w+|projection_store_\w+)\s*\(")
# Store calls that answer no graph data: the gate itself (and its part for
# row security on a topology graph's sources, which reads the mappings and the
# catalog), the mapping, and whether the store answers the snapshot.  Not
# followed.
GATED_STORE_OK = {"graphview_default", "gs_refuse_under_row_security", "graph_store_ensure_loaded",
                  "graph_store_is_loaded", "graph_store_answers_snapshot",
                  "pdb_topology_restricts"}
WRITE_SQL = re.compile(r"\b(INSERT\s+INTO|UPDATE\s+\w|DELETE\s+FROM|TRUNCATE|CREATE\s+(TABLE|INDEX|TEMP)|DROP\s+\w|ALTER\s+\w)", re.I)
SPI_ARGS = {"SPI_execute": 1, "SPI_execute_with_args": 5, "SPI_execute_plan": 3,
            "SPI_execute_plan_with_paramlist": 2, "SPI_exec": None, "SPI_execp": None,
            "SPI_execute_snapshot": None, "SPI_cursor_open": 4}


def split_args(s):
    out, depth, cur, q = [], 0, "", None
    for ch in s:
        if q:
            cur += ch
            if ch == q:
                q = None
            continue
        if ch in "\"'":
            q = ch
        elif ch == "(":
            depth += 1
        elif ch == ")":
            if depth == 0:
                break
            depth -= 1
        elif ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
            continue
        cur += ch
    out.append(cur.strip())
    return out


def resolve(name, from_file):
    cands = c_index.get(name, [])
    same = [c for c in cands if c[0] == from_file]
    if same:
        return same[0]
    glob = [c for c in cands if not c[1]]
    return glob[0] if glob else None


def check_c(entry_sym, label):
    probs = []
    start = resolve(entry_sym, None)
    if start is None:
        return [f"{label}: C symbol {entry_sym} not found"]
    seen = set()
    stack = [(start[0], entry_sym)]
    while stack:
        f, n = stack.pop()
        if (f, n) in seen:
            continue
        seen.add((f, n))
        hit = resolve(n, f)
        if hit is None:
            continue
        hf, _, body = hit
        if n in REVIEWED_LEAVES:
            continue
        if IDENTITY.search(body):
            probs.append(f"{label}: {n} ({hf}) switches identity")
        gated = []
        for g in re.finditer(r"\bif\s*\(\s*!\s*pdb_row_security_restricts\s*\(\s*\)\s*&&", body):
            # the condition and the block it guards
            i, d = g.start() + body[g.start():].index("("), 0
            for j in range(i, len(body)):
                if body[j] == "(":
                    d += 1
                elif body[j] == ")":
                    d -= 1
                    if d == 0:
                        break
            k = j + 1
            while k < len(body) and body[k].isspace():
                k += 1
            if k < len(body) and body[k] == "{":
                d = 0
                for k2 in range(k, len(body)):
                    if body[k2] == "{":
                        d += 1
                    elif body[k2] == "}":
                        d -= 1
                        if d == 0:
                            break
                gated.append((g.start(), k2))
            else:
                gated.append((g.start(), body.find(";", k)))
        refuse_at = body.find("gs_refuse_under_row_security")
        for sc in STORE_CALL.finditer(body):
            if sc.group(1) in GATED_STORE_OK:
                continue
            if 0 <= refuse_at < sc.start():
                continue
            if any(a <= sc.start() <= b for a, b in gated):
                continue
            probs.append(f"{label}: {n} ({hf}) reads the store ({sc.group(1)}) outside "
                         "if (!pdb_row_security_restricts() && ...) and before any gs_refuse_under_row_security")
        for fn, pos in SPI_ARGS.items():
            for mm in re.finditer(r"\b%s\s*\(" % fn, body):
                args = split_args(body[mm.end():])
                if pos is None:
                    probs.append(f"{label}: {n} ({hf}) calls {fn}")
                elif pos < len(args) and args[pos] not in ("true", "1"):
                    probs.append(f"{label}: {n} ({hf}) calls {fn} with read_only {args[pos]}")
        raw = raw_index.get((hf, n), "")
        for lit in re.findall(r'"((?:\\.|[^"\\\n])*)"', raw):
            if WRITE_SQL.search(lit) and re.search(r"\b(SELECT|FROM|INTO|SET)\b", lit, re.I):
                probs.append(f"{label}: {n} ({hf}) has SQL that writes: {lit[:60]}")
            for rel in re.findall(r"\b(?:FROM|JOIN)\s+(?:%s\.|plexaridb\.)?([a-z_][a-z0-9_]*)", lit, re.I):
                if rel.lower().startswith(("pdb_", "_pdb_", "apoc_")) and rel.lower() not in GRAPH_RELATIONS \
                        and not re.search(r"\b%s\s*\(" % re.escape(rel), lit):
                    probs.append(f"{label}: {n} ({hf}) reads {rel}, outside the graph's relations")
        for mm in re.finditer(r"\b(appendStringInfo|psprintf|snprintf)\s*\(", raw):
            args = split_args(raw[mm.end():])
            fmt_i = 2 if mm.group(1) == "snprintf" else 1 if mm.group(1) == "appendStringInfo" else 0
            if fmt_i >= len(args):
                continue
            fmt = args[fmt_i]
            if not re.search(r"\b(SELECT|FROM|WHERE)\b", fmt):
                continue
            specs = re.findall(r"%(?:[-+ #0]*\d*(?:\.\d+)?)(l{0,2}[sdiufgc%])", fmt)
            ai = fmt_i + 1
            for sp in specs:
                if sp == "%":
                    continue
                if sp == "s" and ai < len(args):
                    a = args[ai]
                    if not (re.search(r"quote_(identifier|literal\w*)\s*\(", a) or
                            (re.match(r"^\w+$", a) and re.search(
                                r"\b%s\s*=\s*quote_(identifier|literal\w*)\s*\(" % re.escape(a), raw)) or
                            re.match(r'^"', a) or re.search(r"\b(scope|\w*_clause|\w*sql\w*|\w+\.data)\b", a)):
                        probs.append(f"{label}: {n} ({hf}) splices {a[:40]} into SQL unquoted")
                ai += 1
        for (hfile, hname) in bad_holders:
            if hfile == hf and re.search(r"\b%s\b" % re.escape(hname), body):
                probs.append(f"{label}: {n} ({hf}) uses the backend holder {hname}, kept across calls")
        uses_view = "graphview_default" in body
        for cm in re.finditer(r"\b([a-z_]\w*)\s*\(", body):
            callee = cm.group(1)
            if callee not in c_index or callee == n:
                continue
            target = resolve(callee, hf)
            if target is None:
                continue
            if callee in GATED_STORE_OK or callee in REVIEWED_LEAVES:
                continue
            if STORE_LAYER.search(target[0]):
                # the store layer is a boundary: a call into it is past the
                # gate, or reads graph data the gate never saw
                past = (0 <= refuse_at < cm.start() or any(a <= cm.start() <= b for a, b in gated)
                        or (callee.startswith("graphview_") and uses_view))
                if not past:
                    probs.append(f"{label}: {n} ({hf}) calls the store layer's {callee} past no gate")
                continue
            stack.append((hf, callee))
    return probs


# ---- the SQL definitions --------------------------------------------------
sql_text = ""
for f in tracked("sql/extension", "sql/modules"):
    if f.endswith(".sql") and "/versions/" not in f:
        sql_text += read(f) + "\n"
creates = list(re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(", sql_text, re.I))


def signature(d):
    i = d.index("(")
    depth, j = 0, i
    for j in range(i, len(d)):
        if d[j] == "(":
            depth += 1
        elif d[j] == ")":
            depth -= 1
            if depth == 0:
                break
    args = []
    for a in split_args(d[i + 1:j] + ")"):
        a = re.sub(r"\s+DEFAULT\s+.*$|\s*=.*$", "", a.strip(), flags=re.I | re.S)
        words = a.split()
        if words and words[0].upper() in ("IN", "OUT", "INOUT", "VARIADIC"):
            words = words[1:]
        args.append(" ".join(words[1:] if len(words) > 1 else words).lower())
    return tuple(args)


def definitions(name):
    """The distinct overloads (a module that re-creates one is the same)."""
    out = {}
    for i, m in enumerate(creates):
        if m.group(1).lower() != name:
            continue
        end = creates[i + 1].start() if i + 1 < len(creates) else len(sql_text)
        d = sql_text[m.start():end]
        out.setdefault(signature(d), d)
    return list(out.values())


def check_entry(name):
    defs = definitions(name)
    probs = []
    if not defs:
        return 0, [f"{name}: no CREATE FUNCTION"]
    for d in defs:
        head = d.split("AS", 1)[0] if "MODULE_PATHNAME" in d else d
        if re.search(r"SECURITY\s+DEFINER", d, re.I):
            probs.append(f"{name}: an overload is SECURITY DEFINER")
        for s in re.findall(r"^\s*SET\s+(\w+)", d, re.I | re.M):
            if s.lower() != "search_path":
                probs.append(f"{name}: an overload sets {s}")
        sym = re.search(r"'MODULE_PATHNAME'\s*,\s*'(\w+)'", d)
        if sym:
            probs += check_c(sym.group(1), name)
        else:
            probs.append(f"{name}: a SQL or PL/pgSQL body: not yet examined by this rule")
    return len(defs), probs


passing = []
for c in CANDIDATES:
    n, probs = check_entry(c)
    if probs:
        notes.append((c, probs))
    else:
        passing.append((c, n))

expected = sorted(passing)
got = sorted((n, int(c)) for n, c in listed)
if got != expected:
    have = dict(got)
    for nm, n in expected:
        if nm not in have:
            bad.append(f"{CF}: {nm} passes the rule but is not in scope_rls_readers")
        elif have[nm] != n:
            bad.append(f"{CF}: {nm} pins {have[nm]} overload(s); the SQL defines {n}")
    for nm, n in got:
        if nm not in dict(expected):
            why = dict(notes).get(nm, ["not a candidate"])
            bad.append(f"{CF}: {nm} is listed but does not pass: {why[0]}")

# 4. a test per entry: the Cypher CALL and the SQL call it is compared with
ti = read("test/sql/plexaridb_tenant_isolation.sql")
for nm, _ in got:
    if not re.search(r"CALL\s+pdb[._]%s\s*\(" % re.escape(nm[4:]), ti):
        bad.append(f"test/sql/plexaridb_tenant_isolation.sql: no CALL case for {nm}")
    if not re.search(r"plexaridb\.%s\s*\(" % re.escape(nm), ti):
        bad.append(f"test/sql/plexaridb_tenant_isolation.sql: no SQL call of {nm} to compare with")

def last_if_condition(text):
    """The condition of an if that ends text (only whitespace after its
    closing parenthesis), or ""."""
    for m in reversed(list(re.finditer(r"\bif\s*\(", text))):
        d = 0
        for j in range(m.end() - 1, len(text)):
            if text[j] == "(":
                d += 1
            elif text[j] == ")":
                d -= 1
                if d == 0:
                    break
        if d == 0 and text[j + 1:].strip() == "":
            return text[m.end():j]
    return ""


# 6. the user-procedure catalog is read only outside a restricted session:
#    every lookup of it in exec_call sits behind !pdb_session_restricted()
EC = "src/query/cypher/cypher_exec.c"
ecs = strip_comments(read(EC))
ecf = functions(ecs)
call_body = ecf.get("exec_call", (False, ""))[1]
for m in re.finditer(r"\b(user_proc_require_yield|SPI_execute_plan\s*\(\s*user_proc_plan)\b", call_body):
    # the condition of the innermost if whose block (or single statement)
    # holds the lookup
    d, i, cond = 0, m.start(), ""
    while i > 0:
        i -= 1
        ch = call_body[i]
        if ch == "}":
            d += 1
        elif ch == "{":
            if d == 0:
                break
            d -= 1
    head = call_body[max(0, i - 400):i]
    stmt_start = call_body.rfind(";", 0, m.start())
    single = call_body[max(i, stmt_start + 1):m.start()]
    cond = last_if_condition(single) or last_if_condition(head)
    if not re.search(r"!\s*pdb_session_restricted\s*\(\s*\)", cond):
        bad.append(f"{EC}: exec_call reads the user-procedure catalog ({m.group(1).split()[0]}) "
                   "outside if (... !pdb_session_restricted() ...): its rows are global, and the "
                   "catalog is not a restricted session's to read")
if not re.search(r"\buser_proc_require_yield\s*\(", call_body) or \
        not re.search(r"SPI_execute_plan\s*\(\s*user_proc_plan", call_body):
    bad.append(f"{EC}: exec_call's user-procedure lookups moved: update rule item 6")

# readers ruled out stay out
for nm, _ in listed:
    if nm in NOT_CANDIDATES:
        bad.append(f"{CF}: {nm} is in scope_rls_readers but ruled out: {NOT_CANDIDATES[nm]}")

# 5. CALL only
cfs = strip_comments(cf)
if not re.search(r"cypher_scope_admit_call\s*\([^)]*\)\s*\{[^}]*scope_reader_admitted", cfs, re.S):
    bad.append(f"{CF}: cypher_scope_admit_call does not admit through scope_reader_admitted")
callers = []
for p in SRC:
    for name, (_, body) in functions(strip_comments(read(p))).items():
        if name != "scope_reader_admitted" and re.search(r"\bscope_reader_admitted\b", body):
            callers.append(name)
if callers != ["cypher_scope_admit_call"]:
    bad.append(f"scope_reader_admitted is reached from {callers}; only cypher_scope_admit_call "
               "(a CALL) may admit a reader")
uses = []
for p in SRC:
    for name, (_, body) in functions(strip_comments(read(p))).items():
        if re.search(r"\bcypher_scope_admit_call\s*\(", body) and name != "cypher_scope_admit_call":
            uses.append(name)
if uses != ["call_function_sql"]:
    bad.append(f"cypher_scope_admit_call is called from {uses}; only call_function_sql (a CALL) may")
gate = functions(cfs).get("scope_reader_admitted", (False, ""))[1]
for need, why in ((r"\|\|\s*pdb_engine_scope_set\s*\(\s*\)\s*\)\s*return\s+false",
                   "it does not refuse under an engine scope setting"),
                  (r"pg_class_aclcheck\s*\([^;]*ACL_SELECT\s*\)\s*!=\s*ACLCHECK_OK\s*\)\s*return\s+false",
                   "it does not require SELECT on the store source tables"),
                  (r"if\s*\(\s*!\s*scope_reader_proc_ok\s*\([^;]*\)\s*\)\s*ok\s*=\s*false",
                   "it does not refuse an overload whose catalog row fails"),
                  (r"return\s+ok\s*&&\s*seen\s*==\s*r->overloads\s*;",
                   "it does not require every overload to pass and their count to be the pinned one")):
    if not re.search(need, gate):
        bad.append(f"{CF}: scope_reader_admitted: {why}")
ok = functions(cfs).get("scope_reader_proc_ok", (False, ""))[1]
for need, why in ((r"p->prokind\s*!=\s*PROKIND_FUNCTION\s*\|\|\s*p->prosecdef\s*\)\s*return\s+false",
                   "a SECURITY DEFINER or non-function overload"),
                  (r'strncmp\s*\([^;]*"search_path="\s*,\s*12\s*\)\s*!=\s*0\s*\)\s*return\s+false',
                   "an overload setting anything but search_path")):
    if not re.search(need, ok):
        bad.append(f"{CF}: scope_reader_proc_ok does not refuse {why}")

if bad:
    print("check-restricted-procedures: a reader a restricted CALL runs may read more than the caller:")
    for b in bad:
        print("  " + b)
    for c, probs in notes:
        print(f"  (not admitted) {c}: {probs[0]}")
    sys.exit(1)
print(f"check-restricted-procedures: OK ({len(got)} reader(s) admitted to a restricted CALL; "
      f"{len(notes)} candidate(s) refused)")
for c, probs in notes:
    print(f"  refused {c}: {probs[0]}")
PY
