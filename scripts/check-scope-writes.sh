#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-scope-writes.sh -- a Cypher write leaves no row outside the
# statement's predicates or graph: what a write clause wrote is re-read at
# the clause's flush.
#
# THE CLASS
#
# A scoping setting that filters what a statement reads, and not what it
# writes, lets a SET or CREATE under plexaridb.acl_node_predicate write a
# node the predicate hides (and under acl_edge_predicate, a relationship),
# and lets a relationship to a forged `_id` endpoint under a named graph be
# written as a member of no graph.  Neither the statement nor a later one
# under the same settings can read back what it wrote.
#
# THE RULE (src/query/cypher/)
#
# 1. Every function that writes a node or a relationship the statement can
#    see afterwards -- an INSERT into pdb_nodes, pdb_edges_topology or
#    pdb_edge_payload, schema-qualified or not (directly or through
#    cypher_node_insert, create_node_insert_row, create_node_batch_insert,
#    cypher_edge_insert_sql, cypher_edge_insert or create_edge_batch_insert),
#    an UPDATE of pdb_nodes, pdb_edges or
#    pdb_edge_payload other than a membership removal (SET in_default =
#    false) -- registers what it wrote: cypher_scope_written_node for a
#    node, cypher_scope_written_edge for a relationship.  The insert
#    helpers themselves are exempt (their callers register).
# 2. The registrations are gated: cypher_scope_written_node on
#    cypher_exec_scope_custom_predicate, cypher_scope_written_edge on
#    cypher_exec_scope_edge_predicate, and its created set on the
#    multi-graph test "!(ctx->graph_id == 1 && pdb_use_junction_fastpath())".
# 3. Every flush point calls cypher_scope_check_written:
#    a. each write case of cypher_exec_plan_inner, after the snapshot is
#       refreshed and before it returns;
#    b. the CREATE-chain unroll in cypher_exec_plan, after each CREATE it
#       applies, and the unroll's rows leave through cypher_exec_scope_seal;
#    c. exec_call_subquery, after each run of its body (the standalone
#       body; each batch, before its subtransaction is released);
#    d. exec_foreach, at its end.
# 4. The write executors are called only from the dispatch, the chain
#    unroll, or the executor listed as their caller below, so no path
#    writes without reaching a flush.  exec_when_else runs its arms through
#    cypher_exec_plan.
# 5. The exemption of MERGE's ON CREATE actions (scope_exempt_node /
#    scope_exempt_edge) is set only in exec_merge_node and
#    merge_relationship_row, right after the id it holds is registered, and
#    cleared after the emit; mutate_inline_target_scope alone reads it.
# 6. cypher_scope_check_written clears each count before it re-reads, and
#    the re-read treats a predicate that yields null as hiding its row
#    ("IS NOT TRUE").
#
# KNOWN LIMITS: a function is checked as a whole: one registration of the
# right kind satisfies every write of that kind in it.  The order of the
# calls is read from the text.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
CYP = os.path.join(root, "src/query/cypher")
MUT = os.path.join(CYP, "cypher_exec_mutate.c")
EXEC = os.path.join(CYP, "cypher_exec.c")


def strip(src):
    """Comments to spaces; string literals kept (the SQL is read)."""
    out, i, n = list(src), 0, len(src)
    while i < n:
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif src[i] == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == "\\" else 1
            i = j + 1
        else:
            i += 1
    return "".join(out)


HEAD = re.compile(r"^(\w+)\s*\([^;{]*\)\s*\{", re.M)


def functions(t):
    """name -> (start, body) for every function definition; the body
    starts at its opening brace, at offset start + (len of the head)."""
    out = {}
    for m in HEAD.finditer(t):
        i, depth = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                depth += 1
            elif t[j] == "}":
                depth -= 1
                if depth == 0:
                    out[m.group(1)] = (i, t[i:j + 1])
                    break
    return out


def owner_of(fs, pos):
    for name, (a, bd) in fs.items():
        if a <= pos < a + len(bd):
            return name
    return None


def line_of(t, pos):
    return t.count("\n", 0, pos) + 1


bad = []
srcs = {p: strip(open(p).read()) for p in sorted(glob.glob(os.path.join(CYP, "*.c")))}
funcs = {p: functions(t) for p, t in srcs.items()}

NODE_WRITE = re.compile(r"INSERT INTO (?:%s\.)?pdb_nodes\b|UPDATE pdb_nodes SET (?!in_default)|"
                        r"\b(cypher_node_insert|create_node_insert_row|create_node_batch_insert)\s*\(")
EDGE_WRITE = re.compile(r"INSERT INTO (?:%s\.)?(pdb_edges_topology|pdb_edge_payload)\b|"
                        r"UPDATE (pdb_edges|pdb_edge_payload) SET|"
                        r"UPDATE pdb_edges_topology SET (?!in_default)|"
                        r"\b(cypher_edge_insert_sql|cypher_edge_insert|create_edge_batch_insert)\s*\(")
INSERT_HELPERS = {"cypher_node_insert", "cypher_edge_insert_sql", "cypher_edge_insert",
                  "create_edge_batch_statement", "create_edge_batch_insert",
                  "create_node_insert_row", "create_node_batch_statement",
                  "create_node_batch_insert"}

# 1. Registration.
for path, fs in funcs.items():
    rel = os.path.relpath(path, root)
    for name, (at, b) in fs.items():
        if name in INSERT_HELPERS:
            continue
        for kind, pat, reg in (("node", NODE_WRITE, "cypher_scope_written_node"),
                               ("relationship", EDGE_WRITE, "cypher_scope_written_edge")):
            m = pat.search(b)
            if m and not re.search(r"\b" + reg + r"\s*\(", b):
                bad.append(f"  {rel}:{line_of(srcs[path], at)}: {name} writes a {kind} "
                           f"and does not register it ({reg})")

mut = srcs.get(MUT, "")
mfs = funcs.get(MUT, {})
xt = srcs.get(EXEC, "")
xfs = funcs.get(EXEC, {})

# 2. The gates.
b = mfs.get("cypher_scope_written_node", (0, ""))[1]
if not re.search(r"if\s*\(\s*cypher_exec_scope_custom_predicate\s*\(\s*ctx\s*\)\s*\)", b):
    bad.append("  cypher_scope_written_node: not gated on cypher_exec_scope_custom_predicate")
b = mfs.get("cypher_scope_written_edge", (0, ""))[1]
if not re.search(r"if\s*\(\s*cypher_exec_scope_edge_predicate\s*\(\s*ctx\s*\)\s*\)", b):
    bad.append("  cypher_scope_written_edge: not gated on cypher_exec_scope_edge_predicate")
if not re.search(r"!\s*\(\s*ctx->graph_id\s*==\s*1\s*&&\s*pdb_use_junction_fastpath\s*\(\s*\)\s*\)", b):
    bad.append("  cypher_scope_written_edge: its created set is not gated on "
               "!(ctx->graph_id == 1 && pdb_use_junction_fastpath())")

# 3a. The dispatch.
FLUSH = r"cypher_scope_check_written\s*\(\s*ctx\s*\)\s*;"
inner = xfs.get("cypher_exec_plan_inner", (0, ""))[1]
for case, fn in (("CYP_PLAN_CREATE_NODE", "exec_create_node"),
                 ("CYP_PLAN_CREATE_EDGE", "exec_create_edge"),
                 ("CYP_PLAN_DETACH_DELETE", "exec_delete"),
                 ("CYP_PLAN_SET_PROPERTY", "exec_set_property"),
                 ("CYP_PLAN_SET_LABELS", "exec_set_labels"),
                 ("CYP_PLAN_REMOVE_PROPERTY", "exec_remove_property"),
                 ("CYP_PLAN_REMOVE_LABELS", "exec_remove_labels"),
                 ("CYP_PLAN_MERGE_NODE", "exec_merge_node")):
    m = re.search(r"case\s+" + case + r"\s*:.*?\b" + fn + r"\s*\((.*?)return\s+wrs\s*;", inner, re.S)
    if m is None:
        bad.append(f"  cypher_exec_plan_inner: the {case} case does not call {fn} and return its rows")
        continue
    tail = m.group(1)
    push = tail.find("PushActiveSnapshot")
    fl = re.search(FLUSH, tail)
    if push < 0 or fl is None or fl.start() < push:
        bad.append(f"  cypher_exec_plan_inner: the {case} case does not flush after the "
                   "snapshot is refreshed")

# 3b. The chain unroll.
plan = xfs.get("cypher_exec_plan", (0, ""))[1]
m = re.search(r"apply_create_node_to_rs\s*\(.*?apply_create_edge_to_rs\s*\((.*?)\}\s*pfree\s*\(\s*stack\s*\)"
              r"\s*;(.*?)return\s+rs\s*;", plan, re.S)
if m is None:
    bad.append("  cypher_exec_plan: the CREATE-chain unroll was not found")
else:
    if not re.search(FLUSH, m.group(1)):
        bad.append("  cypher_exec_plan: the chain unroll does not flush after each CREATE")
    if not re.search(r"\bcypher_exec_scope_seal\s*\(\s*plan\s*,\s*rs\s*,\s*ctx\s*\)", m.group(2)):
        bad.append("  cypher_exec_plan: the chain unroll's rows do not leave through "
                   "cypher_exec_scope_seal")

# 3c. CALL bodies.
call = xfs.get("exec_call_subquery", (0, ""))[1]
runs = [r.end() for r in re.finditer(r"cypher_exec_plan\s*\(\s*csq->inner_plan", call)]
if not runs:
    bad.append("  exec_call_subquery: its body runs were not found")
for at in runs:
    fl = re.compile(FLUSH).search(call, at)
    ret = re.compile(r"\breturn\s+rs\s*;").search(call, at)
    if fl is None or (ret is not None and ret.start() < fl.start()):
        bad.append(f"  {os.path.relpath(EXEC, root)}: exec_call_subquery: a run of its body "
                   "returns before its flush")
rel_at = call.find("ReleaseCurrentSubTransaction")
if rel_at < 0:
    bad.append("  exec_call_subquery: the batch's subtransaction release was not found")
else:
    before = [f.start() for f in re.finditer(FLUSH, call) if f.start() < rel_at]
    run_before = [r for r in runs if r < rel_at]
    if not before or not run_before or max(before) < max(run_before):
        bad.append("  exec_call_subquery: a batch is not flushed inside its subtransaction")

# 3d. FOREACH.
fe = xfs.get("exec_foreach", (0, ""))[1]
m = re.search(r"MemoryContextDelete\s*\(\s*iter_ctx\s*\)\s*;(.*?)return\s+rs\s*;\s*\}\s*$", fe, re.S)
if m is None or not re.search(FLUSH, m.group(1)):
    bad.append("  exec_foreach: no flush at its end")

# 4. Who calls the write executors.
CALLERS = {
    "exec_create_node": {"cypher_exec_plan_inner"},
    "exec_create_edge": {"cypher_exec_plan_inner"},
    "exec_delete": {"cypher_exec_plan_inner"},
    "exec_set_property": {"cypher_exec_plan_inner"},
    "exec_set_labels": {"cypher_exec_plan_inner"},
    "exec_remove_property": {"cypher_exec_plan_inner"},
    "exec_remove_labels": {"cypher_exec_plan_inner"},
    "exec_merge_node": {"cypher_exec_plan_inner"},
    "apply_create_node_to_rs": {"exec_create_node", "cypher_exec_plan"},
    "apply_create_edge_to_rs": {"exec_create_edge", "cypher_exec_plan"},
    "merge_relationship_row": {"exec_merge_node"},
    "apply_set_property_inline": {"apply_merge_action_inline"},
    "apply_set_labels_inline": {"apply_merge_action_inline"},
    "apply_remove_property_inline": {"apply_merge_action_inline"},
}
for path, t in srcs.items():
    fs = funcs[path]
    for callee, allowed in CALLERS.items():
        for m in re.finditer(r"(?<![\w>.])" + callee + r"\s*\(", t):
            owner = owner_of(fs, m.start())
            if owner is None or owner == callee:
                continue
            if owner not in allowed:
                bad.append(f"  {os.path.relpath(path, root)}:{line_of(t, m.start())}: {owner} "
                           f"calls {callee}, outside the paths that flush")
we = xfs.get("exec_when_else", (0, ""))[1]
for arm in ("then_plan", "else_plan"):
    if not re.search(r"cypher_exec_plan\s*\(\s*we->" + arm, we):
        bad.append(f"  exec_when_else: its {arm} does not run through cypher_exec_plan")

# 5. The exemption.
for path, t in srcs.items():
    for m in re.finditer(r"\bscope_exempt_(node|edge)\b", t):
        owner = owner_of(funcs[path], m.start())
        rel = os.path.relpath(path, root)
        assign = re.match(r"scope_exempt_\w+\s*=(?!=)", t[m.start():])
        if assign:
            ok = {"node": "exec_merge_node", "edge": "merge_relationship_row"}[m.group(1)]
            if owner in ("cypher_exec_save", "cypher_exec_restore"):
                continue
            if owner != ok:
                bad.append(f"  {rel}:{line_of(t, m.start())}: {owner} sets scope_exempt_{m.group(1)}")
        elif owner not in ("mutate_inline_target_scope", "cypher_exec_save", "cypher_exec_restore"):
            bad.append(f"  {rel}:{line_of(t, m.start())}: {owner} reads scope_exempt_{m.group(1)}")
for fn, kind, reg in (("exec_merge_node", "node", "cypher_scope_written_node"),
                      ("merge_relationship_row", "edge", "cypher_scope_written_edge")):
    b = mfs.get(fn, (0, ""))[1]
    sets = [m for m in re.finditer(r"scope_exempt_" + kind + r"\s*=\s*(\w+)\s*;", b)]
    arm = [m for m in sets if m.group(1) != "0"]
    clear = [m for m in sets if m.group(1) == "0"]
    if not arm:
        bad.append(f"  {fn}: does not set scope_exempt_{kind}")
    for m in arm:
        r = [x.start() for x in re.finditer(r"\b" + reg + r"\s*\(\s*ctx\s*,\s*" + m.group(1) + r"\b", b)]
        if not r or min(r) > m.start():
            bad.append(f"  {fn}: sets scope_exempt_{kind} before registering {m.group(1)}")
        if not any(c.start() > m.start() for c in clear):
            bad.append(f"  {fn}: does not clear scope_exempt_{kind} after its emit")

# 6. The re-read.
cw = mfs.get("cypher_scope_check_written", (0, ""))[1]
for cnt in ("written_node_count", "written_edge_count", "created_edge_count"):
    m = re.search(r"ctx->" + cnt + r"\s*=\s*0\s*;", cw)
    q = re.compile(r"\b(scope_written_hidden|SPI_execute_with_args)\s*\(").search(cw, m.end()) if m else None
    if m is None or q is None:
        bad.append(f"  cypher_scope_check_written: does not clear {cnt} before it re-reads")
hid = mfs.get("scope_written_hidden", (0, ""))[1]
if "IS NOT TRUE" not in hid or not re.search(r"\bcypher_scope_filter\s*\(", hid):
    bad.append("  scope_written_hidden: does not re-read through cypher_scope_filter, a null "
               "predicate hiding its row (IS NOT TRUE)")

if bad:
    print("check-scope-writes:")
    print("\n".join(dict.fromkeys(bad)))
    sys.exit(1)
print("check-scope-writes: every write registers what it wrote, every clause, body and batch "
      "re-reads it at its flush")
PY
