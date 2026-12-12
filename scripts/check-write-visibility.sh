#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-write-visibility.sh -- a write is visible to the rest of the
# statement, through every variable bound to what it wrote.
#
# THE CLASS
#
# A row binds a node or a relationship as a value.  A write that rebuilds
# only the value in the slot it wrote through leaves the rest of the
# statement reading the old value:
# - after a FOREACH body: MATCH (b) FOREACH (x IN [1] | SET b += {x: 7})
#   RETURN keys(b) answers the keys before the write, and an iteration
#   that begins from the row before the FOREACH makes SET b.acc =
#   coalesce(b.acc, 0) + x over [1, 2] store 2;
# - after a CALL body: CALL { WITH b SET b.u = 1 } RETURN b.u is null;
# - through another variable bound to the same node: MATCH (a), (b) WHERE
#   id(b) = id(a) SET a.x = 1 RETURN b.x is null, and so is a WITH alias.
#
# A refresh of only the variables the write went through is not enough
# either: an entity held in a path, a list or a map stays stale; a SET
# over one entity in several rows reads each row's own snapshot, so
# UNWIND [1, 2, 3] ... SET a.cnt = coalesce(a.cnt, 0) + x stores 3; and
# the outer row misses a procedure's write (apoc.create.setProperty) and
# a CALL body's write to an entity it did not import.
#
# THE RULE (src/query/cypher/)
#
# 1. The statement's written set (cypher_exec.c): every write publishes
#    the entity's new value (cypher_written_publish), and the one refresh
#    (cypher_row_refresh_written) gives every node and relationship a row
#    holds -- in a slot or inside a path, a list or a map, at any depth
#    (written_subst descends) -- the value last published for it.
# 2. Every SET and REMOVE write site in cypher_exec_mutate.c (the
#    operators and the MERGE actions' inline forms) publishes the value it
#    stores in the row; each operator refreshes a row before it reads it,
#    so a later row reads what an earlier row wrote; apply_merge_action_
#    inline refreshes the row before and after the action.
# 3. cypher_exec_plan refreshes every node's rows (exec_plan_refresh): a
#    node during which the set grew leaves its rows refreshed.
# 4. exec_foreach refreshes the input row, then its own copy after each
#    body, starts each iteration from that copy and passes it on.
# 5. exec_call_subquery refreshes the outer row before the body imports
#    from it and after the body ran, and emits the refreshed row.
# 6. A procedure CALL that may write (call_function_sql's may_write: a
#    VOLATILE function) refreshes its input
#    row first, then reads again what the row holds
#    (cypher_row_reread_held: the whole set marked stale, the held
#    entities read under the statement's scope) and refreshes the rows it
#    emitted.  A rolled-back IN TRANSACTIONS batch marks what it published
#    stale (cypher_exec_save / cypher_exec_restore).
# 6b. Every function that runs a nested plan -- a FOREACH's update plans, a
#    CALL's inner plan, MERGE's ON CREATE / ON MATCH actions, a WHEN/ELSE
#    arm -- is classified below with how its writes reach the outer row.
# 7. Nothing above a write moves below it (cypher_planner.c):
#    plan_node_writes is the node's own operation by cypher_plan_operation
#    (an unclassified node writing), or a FOREACH, CALL subquery or WHEN/
#    ELSE body that is not cypher_plan_reads_only; every finder that picks
#    a pushed predicate's target -- each function whose prologue stops at
#    plan_bounds_rows(plan), the six find_*_for_*var among them -- stops
#    at plan_node_writes(plan) too; the DISTINCT dedup of a walk's ends
#    tests every node between the Distinct and the walk.
#
# KNOWN LIMITS: the order of calls is read from the text.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
EXEC = os.path.join(root, "src/query/cypher/cypher_exec.c")
MUT = os.path.join(root, "src/query/cypher/cypher_exec_mutate.c")
bad = []


def strip(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def body(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None
    i, d = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            d += 1
        elif t[j] == "}":
            d -= 1
            if d == 0:
                return t[i:j + 1]
    return None


def functions(t):
    out = []
    for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        b = body(t, m.group(1))
        if b is not None:
            out.append((m.group(1), m.end() - 1, m.end() - 1 + len(b)))
    return out


def enclosing(funcs, pos):
    for name, a, b in funcs:
        if a <= pos < b:
            return name
    return None


ex = strip(open(EXEC).read())
mu = strip(open(MUT).read())

# 1. The written set and the one refresh.
for name in ("cypher_written_publish", "cypher_row_refresh_written", "written_subst",
             "cypher_rs_refresh_written", "cypher_row_reread_held", "written_reread",
             "written_stale_all", "written_rollback"):
    if body(ex, name) is None:
        bad.append(f"  {name}: not found in cypher_exec.c")
ws = body(ex, "written_subst") or ""
if not re.search(r"written_subst\s*\(\s*ctx\s*,\s*v\.val\.binary\.data\s*\)", ws):
    bad.append("  written_subst: does not descend into a list or a map")
if "written_current(" not in ws:
    bad.append("  written_subst: does not substitute the value last published")
if "written_subst(" not in (body(ex, "cypher_row_refresh_written") or ""):
    bad.append("  cypher_row_refresh_written: does not refresh through written_subst")
callers = set()
for path, t in ((EXEC, ex), (MUT, mu)):
    fs = functions(t)
    for m in re.finditer(r"\bcypher_row_refresh_written\s*\(", t):
        who = enclosing(fs, m.start())
        if who is not None:
            callers.add(who)
if re.search(r"\bcypher_row_rebind_entity\b|\bwrite_rebind_aliases\b", ex + mu):
    bad.append("  a second refresh (cypher_row_rebind_entity / write_rebind_aliases) is back")

# 2. Every SET and REMOVE write site publishes; every operator refreshes
#    its rows first.
ASSIGN = re.compile(r"\b((?:new_row|row)(?:\.|->)values\[(\w+)\])\s*=(?!=)")
for fn in ("exec_set_property_rows", "exec_set_labels", "exec_remove_property",
           "exec_remove_labels", "apply_set_property_inline",
           "apply_remove_property_inline", "apply_set_labels_inline"):
    b = body(mu, fn)
    if b is None:
        bad.append(f"  {fn}: not found in cypher_exec_mutate.c")
        continue
    sites = list(ASSIGN.finditer(b))
    if not sites:
        bad.append(f"  {fn}: stores no written value in the row (rule out of date)")
    for m in sites:
        end = b.find(";", m.end())
        after = b[end:end + 200]
        want = "cypher_written_publish(ctx, " + m.group(1) + ")"
        if want.replace(" ", "") not in after.replace(" ", ""):
            line = b.count("\n", 0, m.start())
            bad.append(f"  {fn}: stores {m.group(1)} without publishing it (+{line})")
    if fn.startswith("exec_") and not re.search(
            r"cypher_row_refresh_written\s*\(\s*ctx\s*,\s*row\s*\)", b):
        bad.append(f"  {fn}: reads a row before refreshing it from the statement's writes")
ab = body(mu, "apply_merge_action_inline") or ""
if len(re.findall(r"cypher_row_refresh_written\s*\(\s*ctx\s*,\s*row\s*\)", ab)) < 2:
    bad.append("  apply_merge_action_inline: does not refresh the row before and after the action")

# 3. Every node's rows refreshed when the set grew under it.
cp = body(ex, "cypher_exec_plan") or ""
if len(re.findall(r"cypher_exec_plan_inner\s*\(\s*plan\s*,\s*ctx\s*\)\s*;", cp)) != \
        len(re.findall(r"exec_plan_refresh\s*\(\s*ctx\s*,\s*written_at\s*,\s*result\s*\)", cp)) or \
        not re.search(r"written_at\s*=\s*written_mark\s*\(\s*ctx->written\s*\)", cp):
    bad.append("  cypher_exec_plan: runs a node without refreshing its rows (exec_plan_refresh)")
er = body(ex, "exec_plan_refresh") or ""
if not re.search(r"written_mark\s*\(\s*ctx->written\s*\)\s*>\s*mark", er) or \
        "cypher_rs_refresh_written(" not in er:
    bad.append("  exec_plan_refresh: does not refresh the rows of a node that wrote")

# 4. FOREACH.
fb = body(ex, "exec_foreach") or ""
for mk, what in ((r"cypher_row_refresh_written\s*\(\s*ctx\s*,\s*&child_rs->rows\[i\]\s*\)", "reads its input row unrefreshed"),
                 (r"work_row\s*=\s*cypher_row_copy\s*\(\s*&cur\s*\)", "does not start each iteration from its own copy of the row"),
                 (r"cypher_row_refresh_written\s*\(\s*ctx\s*,\s*&cur\s*\)", "does not take the body's writes into its row"),
                 (r"cypher_rs_add_row\s*\(\s*rs\s*,\s*&cur\s*\)", "does not pass on the row as the body left it")):
    if not re.search(mk, fb):
        bad.append(f"  exec_foreach: {what}")

# 5. CALL subquery.
cb = body(ex, "exec_call_subquery") or ""
if not re.search(r"cypher_row_refresh_written\s*\(\s*ctx\s*,\s*&child_rs->rows\[i\]\s*\)", cb):
    bad.append("  exec_call_subquery: the body imports from an unrefreshed row")
if not re.search(r"orow\s*=\s*&orow_buf\s*;\s*if\s*\(\s*body_writes\s*\)\s*\(void\)\s*cypher_row_refresh_written\s*\(\s*ctx\s*,\s*orow\s*\)", cb):
    bad.append("  exec_call_subquery: the outer row does not take what the body wrote")

# 6. Procedure CALLs, and a rolled-back batch.
ec = body(ex, "exec_call") or ""
for mk, what in ((r"call_function_sql\s*\(\s*call->procedure_name\s*,\s*call_shown_name\s*\(\s*call\s*\)\s*,\s*false\s*,\s*&may_write\s*(,\s*&rows_unnamed\s*)?(,\s*call->yield_items\s*,\s*call->yield_count\s*)?(,\s*call->arg_count\s*,\s*&arg_slots\s*)?\)", "does not ask whether the procedure may write"),
                 (r"cypher_row_refresh_written\s*\(\s*ctx\s*,\s*inp\s*\)", "passes an unrefreshed row to the procedure"),
                 (r"cypher_row_refresh_written\s*\(\s*ctx\s*,\s*&rs->rows\[r\]\s*\)", "emits rows unrefreshed after a write")):
    if not re.search(mk, ec):
        bad.append(f"  exec_call: {what}")
# Read again after the call on both of its exits: a result, and none.
if len(re.findall(r"cypher_row_reread_held\s*\(\s*ctx\s*,\s*inp\s*\)", ec)) < 2:
    bad.append("  exec_call: does not read again what the row holds after a write, on each exit")
rh = body(ex, "cypher_row_reread_held") or ""
if "written_stale_all(" not in rh:
    bad.append("  cypher_row_reread_held: leaves the set's other values trusted after a procedure write")
if (body(ex, "written_reread") or "").count("cypher_scope_clause(") < 2:
    bad.append("  written_reread: does not read under the statement's scope")
if "written_mark(" not in (body(ex, "cypher_exec_save") or "") or \
        "written_rollback(" not in (body(ex, "cypher_exec_restore") or ""):
    bad.append("  cypher_exec_save/restore: a rolled-back batch's published values stay trusted")

# 6b. Every function that runs a nested plan, classified.
CLASSIFIED = {
    "exec_foreach": "refreshes its row after each body (cypher_row_refresh_written)",
    "exec_call_subquery": "refreshes the outer row after the body (cypher_row_refresh_written)",
    "merge_emit_rel_row": "actions through apply_merge_action_inline, which publishes and refreshes",
    "exec_merge_node": "actions through apply_merge_action_inline, which publishes and refreshes",
    "exec_when_else": "an arm takes no outer variable: the analyzer refuses one",
}
NESTED = re.compile(r"cypher_exec_plan\s*\(\s*(?:we->then_plan|we->else_plan|csq->inner_plan|update_plan)\b"
                    r"|apply_merge_action_inline\s*\(\s*mn->on_(?:create|match)_plans")
seen = set()
for path in sorted(glob.glob(os.path.join(root, "src/query/cypher/*.c"))):
    t = strip(open(path).read())
    fs = functions(t)
    for m in NESTED.finditer(t):
        who = enclosing(fs, m.start())
        seen.add(who)
        if who not in CLASSIFIED:
            line = t.count("\n", 0, m.start()) + 1
            bad.append(f"  {os.path.relpath(path, root)}:{line}: {who} runs a nested plan "
                       f"and is not classified")
for name in CLASSIFIED:
    if name not in seen:
        bad.append(f"  {name}: classified but runs no nested plan (a stale entry)")

# 7. Nothing above a write moves below it.
PLAN = os.path.join(root, "src/query/cypher/cypher_planner.c")
pl = strip(open(PLAN).read())
nw = body(pl, "plan_node_writes") or ""
if not re.search(r"cypher_plan_operation\s*\(\s*plan\s*\)\s*!=\s*0", nw):
    bad.append("  plan_node_writes: does not test the node's own operation")
for field in ("update_plans", "inner_plan", "then_plan", "else_plan"):
    if not re.search(r"cypher_plan_reads_only\s*\([^;]*" + field, nw):
        bad.append(f"  plan_node_writes: does not test the {field} it holds with cypher_plan_reads_only")
finders = 0
for name, a0, b0 in functions(pl):
    fb = pl[a0:b0]
    if not re.search(r"\bplan_bounds_rows\s*\(\s*plan\s*\)", fb):
        continue
    finders += 1
    if not re.search(r"\bplan_node_writes\s*\(\s*plan\s*\)", fb):
        bad.append(f"  {name}: picks a pushed predicate's target past a write")
for name in ("find_expand_for_dst_var", "find_expand_for_edge_var", "find_scan_for_var",
             "find_varexpand_for_dst_var", "find_varexpand_for_edge_var",
             "find_varexpand_for_path_var"):
    fb = body(pl, name)
    if fb is None or "plan_node_writes(plan)" not in fb:
        bad.append(f"  {name}: not found, or does not stop at a write")
dd = pl.find("dst_safe_for_dedup = true;")
if dd < 0 or "plan_node_writes(between)" not in pl[dd:dd + 800]:
    bad.append("  the DISTINCT dedup of a walk's ends: does not test the nodes between for writes")

if bad:
    print("check-write-visibility:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-write-visibility: one refresh, {len(callers)} callers; {len(seen)} executors of "
      f"nested plans classified; {finders} predicate finders stop at a write")
PY
