#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-acl-audit.sh -- the traversal audit counts what a walk would step
# onto that a predicate hides, at the walk's entry, by structure only.
#
# THE CLASS
#
# plexaridb.acl_traversal_mode 'block' reports, and 'error' refuses, what
# access control hides from a walk.  A count taken at depth 1 alone, as
# every incident relationship of the start (any type, either direction)
# minus the rows the scoped query returned, is wrong both ways: an incoming
# edge or one of another type reports "blocked" with nothing hidden, and a
# row hidden at depth 2 or past it is never counted.  A count taken inside
# one search depends on which search served the walk.  Counting a hidden
# row through the walk's own map or WHERE, or from a start the scope hides,
# would answer questions about rows the session cannot see.
#
# Every step kind needs the audit, not only a variable-length walk: a
# single hop, a fixed chain, a subquery body, a pattern comprehension and a
# NOT pattern step onto hidden rows too, and without an audit 'error' never
# refuses them and 'block' counts nothing.
#
# THE RULE (src/query/cypher/)
#
# 1. ctx->acl_filtered_count is written only by acl_audit_record
#    (cypher_exec_traverse.c), and saved and restored by
#    cypher_exec_save / cypher_exec_restore (cypher_exec.c).
# 2. exec_var_expand_input calls var_expand_acl_audit, under
#    cypher_exec_scope_audited, between reading the start's id and the
#    first search (the zero-length check that opens them).
# 3. No depth-1 audit: nothing tests "depth == 1" beside
#    cypher_exec_scope_audited.
# 4. var_expand_acl_audit checks the start is visible first (a scoped
#    point read), and its hidden-row query selects ids and step depths only
#    (e.edge_id, the step), through cypher_scope_lists_admit and
#    cypher_scope_predicates_fail.
# 5. var_expand_acl_audit never applies the walk's map or WHERE
#    (edge_inline_props, edge_where_expr, node_filter_expr and their
#    renderers).
# 6. No message tells a session to SET acl_traversal_mode (a locked
#    setting), and none speaks of a "BFS depth" (a breadth-first search's
#    depth): the audit is not tied to the search that serves the walk.
#
# 7. Fixed steps: exec_expand marks the chain (ctx->acl_audit_top) under
#    cypher_exec_scope_audited; exec_expand_inner calls
#    expand_chain_acl_audit under it after reading the sources and before
#    the expand SQL; the chain's hops include each hop's pushed NOT
#    patterns; it audits through cypher_acl_audit_pattern.
# 8. cypher_acl_audit_pattern checks its starts are visible first, selects
#    ids only through cypher_scope_lists_admit and
#    cypher_scope_predicates_fail, applies no map or WHERE, and refuses
#    through acl_audit_refuse.
# 9. A subquery body the one-hop evaluator answers (subq_evaluate) and a
#    pattern comprehension call subq_pattern_audit under
#    cypher_exec_scope_audited before their SQL, the comprehension before
#    its memo and its native count; exec_scan_nodes calls
#    scan_anti_join_audit under it before appending the NOT patterns.
# 10. Every try_* tier (one of the ordered fast strategies an operator
#    tries) in cypher_exec.c, cypher_exec_traverse.c and cypher_exec_agg.c
#    declines under a scope (a scope gate in its body), or is classified
#    below with its reason, a gate at its call site checked;
#    exec_expand_exists runs only under !cypher_exec_scope_active; each
#    subquery tier before the audit declines under a scope in its own
#    condition.
# 11. The documented exemptions: multi-tenant.md names each step kind the
#    audit does not cover.
#
# KNOWN LIMITS: the order of calls is read from the source text, not from
# the control flow.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
TRAV = os.path.join(root, "src/query/cypher/cypher_exec_traverse.c")
EXEC = os.path.join(root, "src/query/cypher/cypher_exec.c")


def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)


def body(t, name):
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


def enclosing(t, pos):
    for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        b = body(t, m.group(1))
        if b is not None:
            s = m.end() - 1
            if s <= pos < s + len(b):
                return m.group(1)
    return None


bad = []
srcs = {}
for path in sorted(glob.glob(os.path.join(root, "src/query/cypher/*.c"))):
    srcs[path] = strip_comments(open(path).read())

# 1. Who writes the count.
ALLOWED = {(TRAV, "acl_audit_record"), (EXEC, "cypher_exec_save"),
           (EXEC, "cypher_exec_restore")}
for path, t in srcs.items():
    for m in re.finditer(r"\bacl_filtered_count\s*(\+\+|\+=|-=|=(?!=))", t):
        fn = enclosing(t, m.start())
        if (path, fn) not in ALLOWED:
            bad.append(f"  {os.path.relpath(path, root)}:{t.count(chr(10), 0, m.start()) + 1}: "
                       f"{fn} writes acl_filtered_count")

trav = srcs.get(TRAV, "")
# 2. The call's place.
b = body(trav, "exec_var_expand_input")
if b is None:
    bad.append("  exec_var_expand_input: not found")
else:
    a = b.find("src_id = cypher_jsonb_to_int64(id_datum);")
    c = re.search(r"if\s*\(\s*cypher_exec_scope_audited\s*\(\s*ctx\s*\)\s*\)\s*"
                  r"var_expand_acl_audit\s*\(", b)
    z = b.find("zero_to_self = false;")
    if a < 0 or c is None or z < 0 or not (a < c.start() < z):
        bad.append("  exec_var_expand_input: the audit is not called, under "
                   "cypher_exec_scope_audited, between the start's id and the first search")
# 3. No depth-1 audit.
for path, t in srcs.items():
    for m in re.finditer(r"depth\s*==\s*1\s*&&\s*cypher_exec_scope_audited", t):
        bad.append(f"  {os.path.relpath(path, root)}:{t.count(chr(10), 0, m.start()) + 1}: "
                   "a depth-1 audit")
# 4 and 5. The audit's shape.
a = body(trav, "var_expand_acl_audit")
if a is None:
    bad.append("  var_expand_acl_audit: not found")
else:
    first_q = a.find("SPI_execute")
    vis = a.find('cypher_scope_clause(&sql, "n", PDB_SCOPE_NODE, ctx)')
    if vis < 0 or first_q < 0 or vis > first_q:
        bad.append("  var_expand_acl_audit: does not check the start is visible first")
    if 'SELECT e.edge_id, min(e.depth) + 1 AS step"' not in a:
        bad.append("  var_expand_acl_audit: its hidden-row query selects more than ids and depths")
    for f in ("cypher_scope_lists_admit", "cypher_scope_predicates_fail"):
        if not re.search(r"\b" + f + r"\s*\(", a):
            bad.append(f"  var_expand_acl_audit: does not call {f}")
    for f in ("edge_inline_props", "edge_where_expr", "node_filter_expr",
              "append_inline_props_sql", "append_composite_where_sql"):
        if re.search(r"\b" + f + r"\b", a):
            bad.append(f"  var_expand_acl_audit: applies the walk's map or WHERE ({f})")
# 6. The messages.
for path, t in ((p, open(p).read()) for p in srcs):
    for m in re.finditer(r'"[^"\n]*(acl_traversal_mode\s*=\s*\'filter\'|BFS depth)[^"\n]*"', t):
        bad.append(f"  {os.path.relpath(path, root)}:{t.count(chr(10), 0, m.start()) + 1}: "
                   f"a message telling a session to SET the mode, or speaking of BFS")

EXPR = os.path.join(root, "src/query/cypher/cypher_expr.c")
AGG = os.path.join(root, "src/query/cypher/cypher_exec_agg.c")
expr = srcs.get(EXPR, "")
ex = srcs.get(EXEC, "")


def order(text, fn, marks, what):
    b = body(text, fn)
    if b is None:
        bad.append(f"  {fn}: not found")
        return
    pos = []
    for mk in marks:
        m = re.search(mk, b)
        if m is None:
            bad.append(f"  {fn}: {what} (missing {mk})")
            return
        pos.append(m.start())
    if pos != sorted(pos):
        bad.append(f"  {fn}: {what} (out of order)")


# 7. Fixed steps.
order(trav, "exec_expand",
      [r"if\s*\(\s*cypher_exec_scope_audited\s*\(\s*ctx\s*\)\s*&&\s*!expand_audit_reaches\s*\([^)]*\)\s*\)\s*ctx->acl_audit_top\s*=\s*exp;",
       r"exec_expand_under_limit\s*\(", r"ctx->acl_audit_top\s*=\s*saved_audit_top;"],
      "does not mark the chain under cypher_exec_scope_audited, around the row path")
order(trav, "exec_expand_inner",
      [r"row_valid\[i\]\s*=\s*true;",
       r"if\s*\(\s*cypher_exec_scope_audited\s*\(\s*ctx\s*\)\s*&&\s*!exp->edge_already_bound\s*&&\s*expand_audit_below\s*\(\s*exp\s*\)\s*==\s*NULL\s*\)\s*expand_chain_acl_audit\s*\(",
       r"build_expand_sql\s*\("],
      "does not audit the chain from its sources before the expand SQL")
cb = body(trav, "expand_chain_acl_audit") or ""
for mk in ("anti_join_count", "anti_join_directions", "cypher_acl_audit_pattern("):
    if mk not in cb:
        bad.append(f"  expand_chain_acl_audit: does not read {mk}")
# 8. The pattern audit's shape.
pa = body(trav, "cypher_acl_audit_pattern")
if pa is None:
    bad.append("  cypher_acl_audit_pattern: not found")
else:
    vis = pa.find('cypher_scope_clause(&sql, "n", PDB_SCOPE_NODE, ctx)')
    hid = pa.find('"SELECT DISTINCT e.edge_id"')
    if vis < 0 or hid < 0 or vis > hid:
        bad.append("  cypher_acl_audit_pattern: does not check its starts are visible first, "
                   "or its hidden-row query selects more than ids")
    for f in ("cypher_scope_lists_admit", "cypher_scope_predicates_fail",
              "acl_audit_record", "acl_audit_refuse"):
        if not re.search(r"\b" + f + r"\s*\(", pa):
            bad.append(f"  cypher_acl_audit_pattern: does not call {f}")
    for f in ("edge_inline_props", "edge_where_expr", "node_filter_expr", "dst_labels",
              "append_inline_props_sql", "append_composite_where_sql"):
        if re.search(r"\b" + f + r"\b", pa):
            bad.append(f"  cypher_acl_audit_pattern: applies a map, label or WHERE ({f})")
# 9. The subquery, comprehension and scan routes.
order(expr, "subq_evaluate",
      [r"if\s*\(\s*cypher_exec_scope_audited\s*\(\s*ctx\s*\)\s*\)",
       r"subq_pattern_audit\s*\(", r"initStringInfo\s*\(\s*&from_sql\s*\)"],
      "does not audit the pattern under cypher_exec_scope_audited before its SQL")
comp = re.search(r"if\s*\(\s*!unanchored\s*&&\s*cypher_exec_scope_audited\s*\(\s*ctx\s*\)\s*\)\s*subq_pattern_audit\s*\(", expr)
memo = expr.find("pattern_comp_memo_get(pc,")
nat = expr.find("if (pattern_comp_native_count(path,")
if comp is None or memo < 0 or nat < 0 or not (comp.start() < memo < nat):
    bad.append("  the pattern comprehension does not audit its anchor before its memo and native count")
order(ex, "exec_scan_nodes",
      [r"if\s*\(\s*cypher_exec_scope_audited\s*\(\s*ctx\s*\)\s*\)\s*scan_anti_join_audit\s*\(",
       r"append_scan_anti_joins\s*\(\s*&sql"],
      "does not audit the NOT patterns under cypher_exec_scope_audited before appending them")
sb = body(ex, "scan_anti_join_audit") or ""
if "cypher_acl_audit_pattern(" not in sb:
    bad.append("  scan_anti_join_audit: does not audit through cypher_acl_audit_pattern")
# 10. Every tier declines under a scope, or is classified.
GATE = re.compile(r"cypher_exec_scope_active\s*\(|cypher_exec_scope_row_path_only\s*\(|"
                  r"cypher_exec_scope_audited\s*\(|pdb_ctx_default_graph\s*\(|"
                  r"native_ctx_static_ok\s*\(|graph_store_is_loaded\s*\(|"
                  r"graph_store_ensure_loaded\s*\(")
CLASSIFIED = {
    "try_translate_filter_to_sql": ("helper", "renders a predicate as SQL text; serves no rows"),
    "try_count_call_pushdown": ("exempt", "a procedure's row count: a procedure is not a step"),
    "try_native_chain": ("inside", "try_multihop_collapse"),
    "try_anchored_expand_sql": ("call", None),
    "try_varexpand_level_bfs": ("call", None),
}


def functions(text):
    out = {}
    for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", text, re.M):
        b = body(text, m.group(1))
        if b is not None:
            out[m.group(1)] = (m.end() - 1, b)
    return out


seen = set()
for path in (EXEC, TRAV, AGG):
    text = srcs.get(path, "")
    fns = functions(text)
    for name, (start, b) in fns.items():
        if not name.startswith("try_"):
            continue
        seen.add(name)
        if GATE.search(b):
            continue
        kind = CLASSIFIED.get(name)
        if kind is None:
            bad.append(f"  {os.path.relpath(path, root)}: {name} serves without a scope gate "
                       f"and is not classified")
            continue
        if kind[0] == "helper" and re.search(r"\bSPI_(execute|cursor_open)", b):
            bad.append(f"  {name}: classified a helper, but runs SQL")
        if kind[0] == "inside":
            for m in re.finditer(r"\b" + name + r"\s*\(", text):
                if m.start() == start - len(name) or text[m.start() - 1] == "\n":
                    continue
                if enclosing(text, m.start()) not in (kind[1], name):
                    bad.append(f"  {name}: called outside {kind[1]}")
        if kind[0] == "call":
            for path2 in (EXEC, TRAV, AGG):
                t2 = srcs.get(path2, "")
                for m in re.finditer(r"\b" + name + r"\s*\(", t2):
                    line_start = t2.rfind("\n", 0, m.start()) + 1
                    if re.match(r"\s*(static\s+)?\w", t2[line_start:m.start()]) and \
                       t2[line_start:m.start()].strip() in ("", "static bool", "static CypherResultSet *"):
                        continue
                    if enclosing(t2, m.start()) == name:
                        continue
                    if re.match(r"^\w", t2[line_start:]):
                        continue
                    if not GATE.search(t2[max(0, m.start() - 400):m.start()]):
                        bad.append(f"  {name}: a call with no scope gate before it "
                                   f"({os.path.relpath(path2, root)}:{t2.count(chr(10), 0, m.start()) + 1})")
for name in CLASSIFIED:
    if name not in seen:
        bad.append(f"  {name}: classified but not found (a stale entry)")
order(trav, "exec_expand",
      [r"if\s*\(\s*exp->exists_only\s*&&\s*!cypher_exec_scope_active\s*\(\s*ctx\s*\)\s*\)\s*rs\s*=\s*exec_expand_exists\s*\("],
      "runs exec_expand_exists under a scope")
sq = body(expr, "subq_evaluate") or ""
audit_at = sq.find("subq_pattern_audit(")
tiers = 0
for m in re.finditer(r"\bif\s*\(\s*(?:sub->inner_query\s*==\s*NULL\s*&&\s*)?plexaridb_subq_\w+|"
                     r"\bif\s*\(\s*sub->inner_query\s*==\s*NULL\s*&&\s*sub->match_clauses", sq):
    if audit_at >= 0 and m.start() > audit_at:
        break
    # The tier's own condition: from its "if (" to the parenthesis that
    # closes it.
    o = sq.find("(", m.start())
    depth, j = 0, o
    while j < len(sq):
        if sq[j] == "(":
            depth += 1
        elif sq[j] == ")":
            depth -= 1
            if depth == 0:
                break
        j += 1
    tiers += 1
    if not GATE.search(sq[o:j]):
        bad.append(f"  subq_evaluate: the tier whose condition starts "
                   f"'{sq[m.start():m.start() + 40].strip()}' does not decline under a scope "
                   f"in its condition")
if tiers < 3:
    bad.append(f"  subq_evaluate: expected its three SQL-free tiers before the audit, found {tiers}")
# 11. The documented exemptions.
mt = open(os.path.join(root, "docs/security/multi-tenant.md")).read()
for phrase in ("a node scan or an id lookup", "bound before its step",
               "`apoc.node.degree`", "`shortestPath(a, b)`",
               "a path of a subquery body that no bound node reaches",
               "`MERGE`'s match"):
    if phrase not in mt:
        bad.append(f"  multi-tenant.md: the exemption '{phrase}' is not documented")

if bad:
    print("check-acl-audit:")
    print("\n".join(bad))
    sys.exit(1)
print("check-acl-audit: every step kind is audited from its starts by structure only, "
      "or declines, or is documented exempt; one function writes the count")
PY
