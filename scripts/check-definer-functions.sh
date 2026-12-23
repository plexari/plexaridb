#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-definer-functions.sh -- every SECURITY DEFINER function is reviewed,
# pinned, and run by no role it was not meant for.
#
# THE CLASS
#
# A definer function runs as its owner.  One that PUBLIC may run, with no
# check of its own, lets any role do what the owner may: open to PUBLIC,
# the enterprise SIEM (security information and event management) worker
# functions would hand every tenant's audit trail to a role with no
# privilege and let it mark batches delivered that were never sent.  A
# check that reads session_user is defense in depth only: behind a pool
# that logs in once and switches roles with SET ROLE, session_user is the
# pool login.  The control is the EXECUTE grant, which PostgreSQL checks as
# current_user.
#
# THE RULE
#
# REVIEWED lists every SECURITY DEFINER function by signature, with a class
# and the reason it is a definer:
#   trigger          RETURNS trigger; EXECUTE revoked from PUBLIC by the
#                    install's sweep in
#                    sql/extension/028_definer_trigger_privileges.sql, so
#                    no role attaches it at will.
#   withheld         EXECUTE revoked from PUBLIC; the owner grants it.
#   withheld+guarded withheld, granted to pdb_grant_admin and
#                    pg_database_owner, and its body calls
#                    pdb_check_grant_admin() as defense in depth.
#   granted          withheld, and granted by name to the roles that need it
#                    (the tenant and RBAC writer grants).
#   public           PUBLIC runs it; the reason says why that is safe, and
#                    test/sql/plexaridb_definer_functions.sql calls it as a
#                    role with no privilege.
# The primary check is that regress test: it reads the list (written there
# by --regenerate) against the installed catalog -- every prosecdef
# function listed, its PUBLIC EXECUTE matching its class, its search_path
# pinned.  This script is the second layer, over the SQL sources:
#  1. every SECURITY DEFINER function in sql/extension, sql/modules,
#     and enterprise/sql pins search_path to a list ending in
#     pg_catalog, pg_temp, and its name is in REVIEWED; every REVIEWED name
#     is defined;
#  2. a trigger entry RETURNS trigger; a withheld, withheld+guarded or
#     granted entry is revoked from PUBLIC by name; a withheld+guarded
#     entry's body calls pdb_check_grant_admin(); a granted entry is named
#     in a GRANT EXECUTE; a public entry is revoked nowhere, and the test
#     calls it; no entry but a public one is granted to PUBLIC;
#  3. the regress test's list is REVIEWED;
#  4. a SECURITY DEFINER trigger function whose body names a transition
#     table (any name a REFERENCING clause of these sources gives one)
#     begins with PERFORM _pdb_trigger_forwarded('<its own name>'), and
#     declares no variable with a value, which PL/pgSQL would compute
#     before that first statement; and the C trigger functions name it
#     (a row of definer_triggers in label_counts.c, or a
#     pdb_trigger_call_rows call).  Such a function takes the trigger's
#     rows for rows of the extension's table.
#     Attached by a role to a table of its own it would read that role's
#     rows as the extension's, and withholding EXECUTE does not close that:
#     the grants a registering role is given include every function.  So no
#     trigger names it.  The trigger names a C function that checks the
#     table and the transition tables' names and then calls it
#     (pdb_definer_trigger, pdb_trigger_call_rows), and the function refuses
#     any other caller.
# Pass a repository root to check another tree (check-rule-teeth.sh does,
# on a mutated copy); pass
# --regenerate to rewrite the regress test's list.
set -u
root="."
regen=0
for a in "$@"; do
    case "$a" in
        --regenerate) regen=1 ;;
        *) root="$a" ;;
    esac
done
[ "$root" = "." ] && root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$root" "$regen" <<'PY'
import os, re, subprocess, sys

root, regen = sys.argv[1], sys.argv[2] == "1"
bad = []

TRIGGER_WHY = "maintains the extension's own tables as their owner from a trigger"
VCHANGE_WHY = ("writes the mapped change log as its owner for a role that may write a "
               "registered table but not reach the extension's schema; logs only for the "
               "mapping whose source is the table it fires on (_pdb_vchange_source), and "
               "nothing for a graph that does not exist")
ADMIN_WHY = "an administrator's action on the extension's own catalog"
SIEM_WHY = "the SIEM worker's: reads and moves the audit trail (withheld tables)"
REVIEWED = {
    "_pdb_mapped_edge_payload_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_mapped_edge_write_guard()": ("trigger", TRIGGER_WHY),
    "_pdb_mapped_node_delete_guard()": ("trigger", TRIGGER_WHY),
    "_pdb_mapped_node_write_guard()": ("trigger", TRIGGER_WHY),
    "_pdb_mapped_forget_dropped()": ("withheld", "an sql_drop event trigger: forgets a dropped "
                                       "source's OID in a copying graph's mappings, and takes a "
                                       "topology source, relation or property a CASCADE dropped "
                                       "out of its graph, which the role dropping a table need "
                                       "not reach"),
    "_pdb_mapped_follow_renames()": ("withheld", "a ddl_command_end event trigger: renames a "
                                       "topology source's renamed columns in its mappings and "
                                       "makes its anchor again, which the role altering the "
                                       "table need not reach"),
    "_pdb_vchange_stmt_insert_rows()": ("trigger", VCHANGE_WHY),
    "_pdb_vchange_stmt_delete_rows()": ("trigger", VCHANGE_WHY),
    "_pdb_vchange_stmt_update_rows()": ("trigger", VCHANGE_WHY),
    "_pdb_derived_truncate_reset()": ("trigger", TRIGGER_WHY),
    "_pdb_hooks_attach()": ("withheld", "attaches the hook triggers to the graph tables, "
                            "and detaches them, as the tables' owner"),
    "_pdb_hooks_changed()": ("trigger", "runs _pdb_hooks_attach() after a change to the "
                             "hook registry"),
    "_pdb_edge_after_hook()": ("trigger", TRIGGER_WHY),
    "_pdb_edge_before_hook()": ("trigger", TRIGGER_WHY),
    "_pdb_edge_cascade_delete_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_edge_scope_due()": ("trigger", TRIGGER_WHY),
    "_pdb_edge_scope_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_edge_type_counts_maintain_del_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_edge_type_counts_maintain_ins()": ("trigger", TRIGGER_WHY),
    "_pdb_edge_type_counts_rows_ins()": ("trigger", TRIGGER_WHY),
    "_pdb_edge_type_counts_maintain_upd_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_graph_constraints_build_keys(integer,text)": ("withheld", ADMIN_WHY),
    "_pdb_graph_constraints_create_keys(integer,text)": ("withheld", ADMIN_WHY),
    "_pdb_graph_constraints_changed()": ("trigger", TRIGGER_WHY),
    "_pdb_node_unique_keys_truncate()": ("trigger", TRIGGER_WHY),
    "_pdb_graph_constraints_nodes()": ("trigger", TRIGGER_WHY),
    "_pdb_graph_constraints_keys_unkept()": ("trigger", TRIGGER_WHY),
    "_pdb_graph_constraints_payload()": ("trigger", TRIGGER_WHY),
    "_pdb_graph_constraints_topology()": ("trigger", TRIGGER_WHY),
    "_pdb_label_counts_maintain_del_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_label_counts_maintain_ins()": ("trigger", TRIGGER_WHY),
    "_pdb_label_counts_maintain_upd()": ("trigger", TRIGGER_WHY),
    "_pdb_node_after_hook()": ("trigger", TRIGGER_WHY),
    "_pdb_node_before_hook()": ("trigger", TRIGGER_WHY),
    "_pdb_node_fulltext_rows_ins()": ("trigger", TRIGGER_WHY),
    "_pdb_node_fulltext_rows_upd()": ("trigger", TRIGGER_WHY),
    "_pdb_node_graphs_maintain_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_store_eprop_epoch_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_store_node_epoch_bump()": ("trigger", TRIGGER_WHY),
    "_pdb_store_node_epoch_bump_del_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_store_node_epoch_bump_ins()": ("trigger", TRIGGER_WHY),
    "_pdb_store_node_epoch_bump_upd()": ("trigger", TRIGGER_WHY),
    "_pdb_store_prop_epoch_bump()": ("trigger", TRIGGER_WHY),
    "_pdb_triple_counts_maintain_del_rows()": ("trigger", TRIGGER_WHY),
    "_pdb_triple_counts_maintain_ins()": ("trigger", TRIGGER_WHY),
    "_pdb_triple_counts_rows_ins()": ("trigger", TRIGGER_WHY),
    "_pdb_triple_counts_maintain_upd_rows()": ("trigger", TRIGGER_WHY),
    "pdb_audit_trigger_func()": ("trigger", TRIGGER_WHY),
    "pdb_cdc_edge_trigger_rows()": ("trigger", TRIGGER_WHY),
    "pdb_cdc_node_trigger_rows()": ("trigger", TRIGGER_WHY),
    "pdb_view_track_edges_changes()": ("trigger", TRIGGER_WHY),
    "pdb_view_track_nodes_changes()": ("trigger", TRIGGER_WHY),
    "pdb_count_store_compact()": ("withheld", "folds the count deltas into the base as their owner"),
    "pdb_graph_constraint_keys_home(text,boolean,integer)": ("withheld", ADMIN_WHY),
    "_pdb_session_connect(text,text,text)": ("withheld", "registers a Bolt session; the Bolt server calls it as its pool login"),
    "_pdb_session_forget(text)": ("withheld", "forgets a Bolt session and its hooks; the Bolt server calls it as its pool login"),
    "_pdb_edge_type_register(text)": ("granted", "assigns a new edge type its id in the shared catalog; "
                                      "granted to the roles that may write edges"),
    "_pdb_view_tracking_sync()": ("trigger", "turns the graph tables' change-log triggers on and "
                                  "off, which only their owner may do"),
}
CLASSES = {"trigger", "withheld", "withheld+guarded", "granted", "public"}
TEST = "test/sql/plexaridb_definer_functions.sql"
ENT_TEST = "test/sql/plexaridb_enterprise_definers.sql"


def tracked(*paths):
    out = subprocess.run(["git", "-C", root, "ls-files", *paths], capture_output=True,
                         text=True).stdout.split()
    return [p for p in out if os.path.exists(os.path.join(root, p))]


def read(p):
    return open(os.path.join(root, p), encoding="utf-8", errors="replace").read()


def strip_sql(t):
    return re.sub(r"--[^\n]*", "", t)


# The enterprise extension's definers live with it (enterprise/, private):
# where it is present they are reviewed by the same rules and listed in its
# own regress test.
CORE_REVIEWED = dict(REVIEWED)
ENT_REVIEWED = {}
_ent = os.path.join(root, "enterprise", "reviewed_definers.py")
if os.path.exists(_ent):
    _g = {"TRIGGER_WHY": TRIGGER_WHY, "ADMIN_WHY": ADMIN_WHY, "SIEM_WHY": SIEM_WHY}
    exec(compile(open(_ent, encoding="utf-8").read(), _ent, "exec"), _g)
    ENT_REVIEWED = _g["ENTERPRISE_REVIEWED"]
    for _k in ENT_REVIEWED:
        if _k in REVIEWED:
            bad.append(f"{_k} is reviewed twice: in this script and in enterprise/reviewed_definers.py")
    REVIEWED = {**REVIEWED, **ENT_REVIEWED}

files = [f for f in tracked("sql/extension", "sql/modules", "enterprise/sql")
         if f.endswith(".sql") and "/versions/" not in f]
sql = {f: strip_sql(read(f)) for f in files}
allsql = "\n".join(sql.values())

for k, (cls, why) in REVIEWED.items():
    if cls not in CLASSES:
        bad.append(f"REVIEWED[{k}]: unknown class {cls}")
    if not why:
        bad.append(f"REVIEWED[{k}]: no reason")
names = {}
for k in REVIEWED:
    names.setdefault(k.split("(")[0].lower(), []).append(k)

revoked = set()
for r in re.findall(r"REVOKE\s+(?:ALL|EXECUTE)(?:\s+PRIVILEGES)?\s+ON\s+FUNCTION\s+([^;]*?)\s+FROM\s+PUBLIC",
                    allsql, re.I | re.S):
    revoked.update(n.lower() for n in re.findall(r"(?:\w+\.)?(\w+)\s*\(", r))
public_granted = set()
for g in re.findall(r"GRANT\s+(?:ALL|EXECUTE)[^;]*?FUNCTION\s+([^;]*?)\s+TO\s+[^;]*\bPUBLIC\b",
                    allsql, re.I | re.S):
    public_granted.update(n.lower() for n in re.findall(r"(?:\w+\.)?(\w+)\s*\(", g))
granted_by_name = set(n.lower() for n in re.findall(
    r"GRANT\s+EXECUTE\s+ON\s+FUNCTION\s+(?:%I\.|\w+\.)?(\w+)\s*\(", allsql, re.I))

# The names the triggers of these sources give their transition tables.
transition = set(n.lower() for n in re.findall(
    r"\b(?:OLD|NEW)\s+TABLE\s+(?:AS\s+)?(\w+)", allsql, re.I))
# The rows functions the C trigger functions hand a call to.
_c = "".join(read(p) for p in tracked("src/engine") if p.endswith(".c"))
_table = re.search(r"definer_triggers\[\]\s*=\s*\{(.*?)\n\};", _c, re.S)
forwarded = {m + "_rows" for m in re.findall(r'\{"(\w+)"', _table.group(1) if _table else "")}
forwarded |= set(re.findall(r'"(\w+)"\s*\)\s*;', " ".join(
    re.findall(r"pdb_trigger_call_rows\([^;]*;", _c))))
forwarded |= set(re.findall(r'rows_fn = "(\w+)"', _c))

seen = set()
for f, t in sql.items():
    creates = list(re.finditer(r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:\w+\.)?(\w+)\s*\(", t, re.I))
    for i, m in enumerate(creates):
        end = creates[i + 1].start() if i + 1 < len(creates) else len(t)
        d = t[m.start():end]
        body_at = d.find("$$")
        head = d[:body_at] if body_at >= 0 else d[:d.find(";") + 1]
        if body_at >= 0:
            last = d.rfind("$$")
            tail = d[last:d.find(";", last) + 1]
        else:
            tail = ""
        if not re.search(r"SECURITY\s+DEFINER", head + tail, re.I):
            continue
        n = m.group(1).lower()
        seen.add(n)
        line = t.count("\n", 0, m.start()) + 1
        sp = re.search(r"SET\s+search_path\s*(?:=|TO)\s*([^\n]+)", head + tail, re.I)
        if not sp or not re.search(r"pg_catalog\s*,\s*pg_temp\s*$", sp.group(1).strip().rstrip(";")):
            bad.append(f"{f}:{line}: SECURITY DEFINER {n} does not pin search_path to a list "
                       "ending in pg_catalog, pg_temp")
        if n not in names:
            bad.append(f"{f}:{line}: SECURITY DEFINER {n} is not in REVIEWED: list it with its "
                       "class and why it runs as its owner")
            continue
        for k in names[n]:
            cls = REVIEWED[k][0]
            if cls == "trigger" and not re.search(r"RETURNS\s+trigger", head, re.I):
                bad.append(f"{f}:{line}: {k} is listed as a trigger and does not return one")
            if cls in ("withheld", "withheld+guarded", "granted") and n not in revoked:
                bad.append(f"{f}:{line}: {k} is listed {cls} and nothing revokes it from PUBLIC")
            if cls == "withheld+guarded" and not re.search(r"\bpdb_check_grant_admin\s*\(\s*\)", d):
                bad.append(f"{f}:{line}: {k} is listed withheld+guarded and its body does not call "
                           "pdb_check_grant_admin()")
            if cls == "granted" and n not in granted_by_name:
                bad.append(f"{f}:{line}: {k} is listed granted and no GRANT EXECUTE names it")
            if cls == "public" and n in revoked:
                bad.append(f"{f}:{line}: {k} is listed public and is revoked from PUBLIC: list it "
                           "withheld")
            if cls != "public" and n in public_granted:
                bad.append(f"{f}:{line}: {k} is listed {cls} and a GRANT gives it to PUBLIC")
        # 4. a definer trigger function that reads a transition table is
        # reached only through a C trigger function that checked its trigger
        if (re.search(r"RETURNS\s+trigger", head, re.I) and transition
                and re.search(r"\b(?:%s)\b" % "|".join(sorted(transition)), d[body_at:])):
            first = re.search(r"\bBEGIN\s+(.*?);", d[body_at:], re.S)
            want = f"PERFORM _pdb_trigger_forwarded('{m.group(1)}')"
            declared = d[body_at:first.start()] if first else ""
            if m.group(1) not in forwarded:
                bad.append(f"{f}:{line}: no C trigger function hands a call to {n}: list the "
                           "trigger function in definer_triggers (label_counts.c)")
            if not first or " ".join(first.group(1).split()) != want \
                    or re.search(r"(?<![:<>!])=|:=", declared) \
                    or re.search(r"\bDEFAULT\b", declared, re.I):
                bad.append(f"{f}:{line}: SECURITY DEFINER trigger function {n} reads a transition "
                           f"table, so its first statement must be {want}, with no variable "
                           "given a value in its declaration, which would be computed before "
                           "that statement; and a C trigger function that checks the trigger's table and transition tables calls "
                           "it (pdb_definer_trigger)")
for n in names:
    if n not in seen:
        bad.append(f"REVIEWED lists {n}, which no SQL source defines as SECURITY DEFINER: remove it")

# 3. the regress tests' lists: the core definers in TEST, the enterprise
# extension's in ENT_TEST (only where enterprise/ is present)
BEGIN, END = "-- BEGIN DEFINERS", "-- END DEFINERS"
tests = [(TEST, CORE_REVIEWED)]
if ENT_REVIEWED:
    tests.append((ENT_TEST, ENT_REVIEWED))
for test, listed in tests:
    rows = "\n".join(f"    ('{k}', '{c}')," for k, (c, _) in sorted(listed.items()))
    block = BEGIN + "\nINSERT INTO public.w436_definers (fn, class) VALUES\n" + rows.rstrip(",") + ";\n" + END
    tp = os.path.join(root, test)
    tt = open(tp, encoding="utf-8").read() if os.path.exists(tp) else ""
    cur = re.search(re.escape(BEGIN) + r".*?" + re.escape(END), tt, re.S)
    if regen:
        if not cur:
            print(f"check-definer-functions: {test} has no {BEGIN} block")
            sys.exit(1)
        open(tp, "w", encoding="utf-8").write(tt[:cur.start()] + block + tt[cur.end():])
        print(f"check-definer-functions: regenerated {test} ({len(listed)} functions)")
        continue
    if not cur or cur.group(0) != block:
        bad.append(f"{test}: its definer list is not REVIEWED: run scripts/check-definer-functions.sh "
                   "--regenerate and review the test's answers")
    for k, (c, _) in listed.items():
        if c == "public":
            n = k.split("(")[0]
            sec = tt[tt.find("-- PUBLIC DEFINERS"):] if "-- PUBLIC DEFINERS" in tt else ""
            if not re.search(r"\b%s\s*\(" % re.escape(n), sec):
                bad.append(f"{test}: the public definer {k} is not called in its PUBLIC DEFINERS section")
if regen:
    sys.exit(0)

if bad:
    print("check-definer-functions: a SECURITY DEFINER function is unreviewed, unpinned or run "
          "by a role it was not meant for:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-definer-functions: OK ({len(REVIEWED)} definers reviewed, "
      f"{sum(1 for c, _ in REVIEWED.values() if c == 'public')} public)")
PY
