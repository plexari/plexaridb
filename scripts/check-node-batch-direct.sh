#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-node-batch-direct.sh -- the node batch written without its INSERT
# statement runs the statement's whole trigger sequence and asks its
# privileges.
#
# THE CLASS
#
# A direct table-AM insert (table_tuple_insert and its siblings) fires no
# trigger by itself: a node written that way has no uniqueness key, no
# tenant stamp, no label count and no graph membership, and no privilege
# was asked for it.  check-constraint-enforcement.sh and check-tenant-stamp.sh
# refuse such an insert outside the access method.  create_node_batch_direct
# in src/query/cypher/cypher_exec_mutate.c is the one exception they admit,
# because it writes as COPY does: the executor's trigger machinery around
# each row, the statement's privileges asked first.
#
# THE RULE
#
#   1. create_node_batch_direct calls, in this order:
#      ExecCheckPermissions, AfterTriggerBeginQuery, MakeTransitionCaptureState,
#      ExecBSInsertTriggers, ExecBRInsertTriggers, ExecConstraints,
#      table_tuple_insert, ExecInsertIndexTuples, ExecARInsertTriggers,
#      ExecASInsertTriggers, AfterTriggerEndQuery; table_tuple_insert once and
#      no other table-AM write; the permission asks ACL_INSERT | ACL_SELECT
#      with insertedCols built over node_batch_cols.
#   2. create_node_batch_direct_relid declines (returns InvalidOid) on the
#      switch off, a tenant set, row security enabled or forced, a rule, a
#      CHECK constraint, a generated column, or a trigger outside the
#      extension (rel_runs_user_trigger), and opens the table under
#      RowExclusiveLock.
#   3. create_node_batch_direct is called only from create_node_batch_insert,
#      after its BeginInternalSubTransaction, with the relid
#      create_node_batch_direct_relid answered.
#
# The path-level tests are plexaridb_create_endpoints (the rows both ways,
# a named graph, a tenant, a CHECK constraint, a rule, the uniqueness
# constraint) and TAP 049_node_batch_privileges (a role without INSERT, or
# without INSERT on a column written).  check-rule-teeth.sh breaks each rule.
#
# KNOWN LIMITS: the order is read from the text of the function, not from
# each path through it.
#
# Exit 0 when clean, 1 with the offending lines otherwise.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

P = "src/query/cypher/cypher_exec_mutate.c"
src = open(P, encoding="utf-8", errors="replace").read()
text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
bad = []


def body(name):
    m = re.search(r"\n" + name + r"\([^)]*\)\n\{(.*?)\n\}\n", text, re.S)
    return m.group(1) if m else None


d = body("create_node_batch_direct")
if d is None:
    bad.append(f"{P}: create_node_batch_direct is gone; update this check and "
               "check-constraint-enforcement.sh, check-tenant-stamp.sh")
else:
    order = ["ExecCheckPermissions(", "AfterTriggerBeginQuery(", "MakeTransitionCaptureState(",
             "ExecBSInsertTriggers(", "ExecBRInsertTriggers(", "ExecConstraints(",
             "table_tuple_insert(", "ExecInsertIndexTuples(", "ExecARInsertTriggers(",
             "ExecASInsertTriggers(", "AfterTriggerEndQuery("]
    pos = -1
    for call in order:
        i = d.find(call, pos + 1)
        if i < 0:
            bad.append(f"{P}: create_node_batch_direct must call {call[:-1]} after "
                       f"{order[order.index(call) - 1][:-1] if order.index(call) else 'its start'}: "
                       "the statement's trigger sequence, in order")
            break
        pos = i
    if len(re.findall(r"\b(table_tuple_insert|table_multi_insert|simple_table_tuple_insert|"
                      r"table_tuple_update|heap_insert|heap_multi_insert)\s*\(", d)) != 1:
        bad.append(f"{P}: create_node_batch_direct writes through table_tuple_insert once "
                   "and no other table-AM call")
    if not re.search(r"requiredPerms\s*=\s*ACL_INSERT\s*\|\s*ACL_SELECT;", d):
        bad.append(f"{P}: create_node_batch_direct must ask INSERT and SELECT "
                   "(requiredPerms = ACL_INSERT | ACL_SELECT), the statement's privileges")
    if not re.search(r"insertedCols\s*=\s*bms_add_member\(perm->insertedCols,", d) or \
            "node_batch_cols[i]" not in d:
        bad.append(f"{P}: create_node_batch_direct must name each written column "
                   "(node_batch_cols) in insertedCols")

r = body("create_node_batch_direct_relid")
if r is None:
    bad.append(f"{P}: create_node_batch_direct_relid is gone")
else:
    flat = re.sub(r"\s+", " ", r)
    need = {
        "the switch and a tenant":
            "if (!plexaridb_create_node_batch_direct || pdb_tenant_active()) return InvalidOid;",
        "row security": "!rel->rd_rel->relrowsecurity && !rel->rd_rel->relforcerowsecurity",
        "a rule": "rel->rd_rules == NULL",
        "a trigger outside the extension": "!rel_runs_user_trigger(rel)",
        "a CHECK constraint or a generated column":
            "ok = constr->num_check == 0 && !constr->has_generated_stored;",
        "the insert's lock": "table_open(relid, RowExclusiveLock)",
    }
    for what, s in need.items():
        if s not in flat:
            bad.append(f"{P}: create_node_batch_direct_relid must decline on {what} ({s})")

callers = [m.start() for m in re.finditer(r"\bcreate_node_batch_direct\(", text)]
defn = re.search(r"\ncreate_node_batch_direct\(", text)
ins = body("create_node_batch_insert") or ""
uses = [c for c in callers if defn is None or c != defn.start() + 1]
if len(uses) != 1 or "create_node_batch_direct(direct," not in ins:
    bad.append(f"{P}: create_node_batch_direct is called once, from create_node_batch_insert")
else:
    b = ins.find("BeginInternalSubTransaction(")
    c = ins.find("create_node_batch_direct(direct,")
    if b < 0 or c < b or "Oid direct = create_node_batch_direct_relid();" not in re.sub(r"\s+", " ", ins):
        bad.append(f"{P}: create_node_batch_insert calls create_node_batch_direct inside its "
                   "subtransaction, with the relid create_node_batch_direct_relid answered")

if bad:
    print("check-node-batch-direct:")
    print("\n".join("  " + b for b in bad))
    sys.exit(1)
print("check-node-batch-direct: the node batch's direct write runs the statement's "
      "triggers in order, asks its privileges, and declines where it cannot")
PY
