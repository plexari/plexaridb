#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-row-security.sh -- no SQL-callable reader of the graph store
# answers under row security.
#
# THE CLASS
#
# The store holds every node and edge and applies no policy.  A function
# that returns what it holds -- ids, properties, labels, adjacency, per-label
# or per-type counts -- answers a role that row security restricts with rows
# that role cannot read, since every role holds EXECUTE on the schema's
# functions.  Such readers sit beside the Cypher executor's tiers (the
# strategies an operator tries, cheapest first): properties by id, the
# label and value lookups, the walks, the tallies.
#
# THE RULE
#
# Every PG_FUNCTION_INFO_V1 function in src/engine/csr/graph_store.c either
#   - raises the shared refusal: its body calls
#     gs_refuse_under_row_security() or csr_primitive_gate() (which does);
#   - is a counter: its body only returns a static tally;
#   - or is named below, with why it returns no node or edge data.
# A new SQL-callable function in the store fails this check until it takes
# one of the three.
#
# And every function listed as a write or maintenance entry point is
# revoked from PUBLIC in the extension's SQL: those write the store directly
# and apply no policy either, so they are the owner's (the access method
# calls their C functions, not the SQL ones).
#
# And the node-key readers (src/engine/tam/tam_keys.c), which read any
# node's property by id:
#   - pdb_node_key and pdb_node_key_text call gs_refuse_under_row_security();
#   - the planner's targets, pdb_node_key_scan / _scan_text, are declared
#     STRICT with a pdb_scan_token third argument, and key_mutator builds
#     only those, with a token Const;
#   - pdb_scan_token's input raises, and the type is declared with no
#     RECEIVE or SEND and its USAGE revoked from PUBLIC (the regress test
#     asserts the rest from the catalog);
#   - key_rewrite_query leaves a level that is not a SELECT unrewritten,
#     and key_mutator never rewrites a Var of the result relation or of ON
#     CONFLICT's excluded row;
#   - every PG_FUNCTION_INFO_V1 in tam_keys.c is classified here.
#
# And the readers that answer a restricted caller by judging each row
# (cypher_visibility.c):
#   - the store's filtered readers raise the shared refusal when handed no
#     visibility object, and raise when the base they were admitted to is
#     gone, never returning fewer rows;
#   - they read a run the way the statement's gate said
#     (graph_store_ready_filtered's mode): the base; the base merged with
#     the fold segments; or, with relationship entries pending and no
#     segment, the snapshot's merge (graph_store_view_run_copy) for a node
#     the edge-touched set names, every node while the set is past its cap,
#     only while no type the base cannot name and no property version of a
#     base relationship is pending (in the delta or, for the segment merge,
#     in a segment) but a relationship delete's own tombstone -- no
#     container, the base holds the edge, a topology delete by the same
#     writer (staged: the same command), no add of the id pending anywhere,
#     and no add of any id the base holds -- a flag only the filtered gate
#     reads, while the unrestricted overlay (gs_etouched_use) keeps its
#     read-scope test and reads neither flag, and the native loaders keep
#     refusing on any version; never segments and pending entries together, and never
#     on a standby (a base is no newer than any snapshot only on the primary
#     whose fold admission judged them), never the unrestricted overlay or
#     the read scope;
#   - only the functions named below call them, native_filter() or the
#     readiness test, and each that reads a run also judges nodes
#     (cypher_visibility_node);
#   - the session's tally counts admitted nodes only (a count of judged
#     nodes would be a count of hidden neighbours), and the chain tier (a
#     walk of several hops in the store without SQL) charges its scan
#     budget after the judgement;
#   - the chain tier under an object runs forward, bounded or from its
#     terminals, never split at a meet or closed; picks its direction from
#     rows the caller sees, not the store's fan-out; judges every seed; and
#     reads the epoch licensing its columns as the server, not as a caller
#     the tenant grant withholds it from;
#   - the walk fetches a restricted caller's path relationships from the
#     relationship view, never by TID; the untyped hop names a relationship
#     by its type's name in the base and declines a name that may be cut;
#   - the object is built only by cypher_exec_visibility.
#   - the object is judged for the current user alone: the build declines
#     for a frame running as another user and for a changed session user,
#     and the file reads no other identity;
#   - the edge rules the matcher accepts are texts pdb_enable_rls writes.
#   - nothing a policy holds is evaluated when the filter is built: the
#     fold puts a Param, evaluated at the first row that asks, in place of
#     each part that reads no column, and a sub-select runs only in a
#     subtransaction whose error declines the build.
#
# And the counts and whole-graph algorithms answered from the store under
# row security:
#   - a label count reads a store tally under row security only through the
#     statement's object: try_count_scan_pushdown asks cypher_exec_visibility,
#     the tally's licence (graph_store_node_tally_ready_filtered, which
#     raises the shared refusal with no object, holds the node epoch and
#     the snapshot floor) and the object's verdict on the label
#     (cypher_visibility_label), and nothing else asks that licence;
#   - cypher_visibility_label declines for a tenant scope it applies and
#     for quals the labels-only walker refuses, and evaluates in a
#     subtransaction whose error declines (vis_judge_built_rows); the walker
#     refuses a column read no listed operator vouches for;
#   - a count or PageRank by node group: cypher_visibility_groups runs the
#     same walker with the properties vouched for only as -> or ->> with the
#     constant key tenant_id (vis_group_key_read; the operators by OID), the
#     one key gs_build_node_groups groups by, and evaluates them in one
#     subtransaction as above; the
#     groups' licence (graph_store_node_groups_ready) holds the tally's and
#     refuses any node entry in the delta, shared or this transaction's,
#     any fold segment and a standby, reading the slot under its lock; the
#     count judges only the groups carrying its label; PageRank judges
#     every group or none, on the base the caller asked about; a node's
#     group id out of range raises; and the
#     groups are read by the listed functions alone (GROUP_READERS);
#   - an algorithm runs under an object only through the shared gate
#     algo_under_row_security, called from the entry points listed below,
#     each naming every relation its SQL form reads (listed below); the gate
#     alone opens cypher_visibility_with_call, checks SELECT on each of them
#     and asks the snapshot's base before, and its runner (algo_masked_run)
#     that the base alone answers (cypher_visibility_store_base_alone: the
#     masks are over the base's slots) before building the masks, which
#     only it builds (gs_visibility_masks); every kernel that takes masks
#     checks them first (gs_masks_check), so one handed GS_MASKS_NONE for a
#     restricted caller refuses;
#   - the count of a typed hop is the one other reader of masks
#     (count_edge_type_masked), behind the same two questions and more: the
#     base alone answers, the label tally's licence holds (no node written
#     since the build, a build older than the snapshot), not on a standby,
#     no projection in force, both ends labelled and proved by the type.
#     It takes the masks only where no node is judged on its own row
#     (gs_visibility_masks_by_verdict), so no policy a user wrote runs
#     outside a subtransaction, and its kernel
#     (graph_store_masked_type_count) checks the masks before and after its
#     walk without raising: a changed base is the SQL form's to answer, not
#     an error a restricted caller could read;
#   - graph_store_pagerank_filtered raises the shared refusal with no
#     object, judges every node by cypher_visibility_node -- or, for a node
#     of a clean type, by the type's cypher_visibility_label verdict, and on
#     its own row where that verdict declines -- and every relationship
#     type by cypher_visibility_edge_type; it drops the masks only when
#     every node is admitted and every type open; and it is called by the
#     listed runners alone.
#
# KNOWN LIMITS: the store's own file only; the readers elsewhere (the graph
# view, the analytics dispatch, the Cypher tiers) are held by the
# plexaridb_tenant_isolation suite.  A body that refuses only on some branch
# passes.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - src/engine/csr/graph_store.c <<'PY'
import bisect
import re
import sys

# name -> why it returns no node or edge data
NO_GRAPH_DATA = {
    "pdb_mapped_note_pending": "sets a flag in the caller's own backend; reads nothing",
    "pdb_store_note_index_declared": "sets a flag in the caller's own backend; reads nothing",
    # writes, not readers: revoked from PUBLIC (checked below), since a
    # direct call applies no policy
    "pdb_node_props_write": "write",
    "pdb_node_props_delete": "write",
    "pdb_edge_props_write": "write",
    "pdb_edge_props_delete": "write",
    "graph_store_delta_add_pg": "write",
    "graph_store_delta_remove_pg": "write",
    "graph_store_note_edge_update_pg": "write",
    "graph_store_truncate_trigger": "write",
    # maintenance: builds, folds, test hooks that plant state; revoked
    # from PUBLIC like the writes
    "graph_store_build_pg": "maintenance",
    "graph_store_minor_fold_pg": "maintenance",
    "graph_store_segment_plant_pg": "maintenance",
    "pdb_graph_store_stage_capacity_selftest": "maintenance",
    # the install script's stamp of the store identity row
    "pdb_store_identity_stamp": "maintenance",
    # zeroes this session's tier counters
    "graph_store_gai_stats_reset_pg": "counter reset",
    # the store's state: sizes, flags, timings, id high-water marks,
    # type-level endpoint proofs
    "graph_store_info_pg": "state",
    "pdb_store_node_index_online": "state",
    "graph_store_health_pg": "state",
    "graph_store_pool_info_pg": "state",
    "graph_store_build_phases_pg": "state",
    "graph_store_typed_runs_pg": "state",
    "pdb_store_fresh_for_tallies": "state",
    "pdb_graph_store_tids_fresh": "state",
    "pdb_store_publish_stats": "state",
    "pdb_graph_reader_stats": "state",
    "pdb_delta_read_stats": "state",
    "pdb_store_max_node_id": "state",
    "pdb_store_max_edge_id": "state",
    "graph_store_edge_endpoint_types_pg": "state",
    # planner support functions: estimates, never rows
    "pdb_csr_degree_support": "planner support",
    "pdb_csr_topk_support": "planner support",
    "pdb_friends_within_support": "planner support",
    "pdb_csr_expand_support": "planner support",
}

src = open(sys.argv[1]).read()
names = re.findall(r"^PG_FUNCTION_INFO_V1\((\w+)\);", src, re.M)
counter = re.compile(r"\{\s*(\(void\) fcinfo;\s*)?PG_RETURN_INT64\((\(int64\)\s*)?\w+(\(\))?\);\s*\}$")
refuses = re.compile(r"\b(gs_refuse_under_row_security|csr_primitive_gate)\(")
bad = []
for name in names:
    m = re.search(r"^" + name + r"\(PG_FUNCTION_ARGS\)\n\{", src, re.M)
    if m is None:
        bad.append(f"{name}: no definition found")
        continue
    i, depth = m.end(), 1
    while depth:
        depth += {"{": 1, "}": -1}.get(src[i], 0)
        i += 1
    body = src[m.end() - 1:i]
    if refuses.search(body) or counter.search(body) or name in NO_GRAPH_DATA:
        continue
    line = src[:m.start()].count("\n") + 1
    bad.append(f"src/engine/csr/graph_store.c:{line}: {name}")
for name in NO_GRAPH_DATA:
    if name not in names:
        bad.append(f"{name}: listed as returning no graph data, but not defined")

# The write and maintenance entry points leave PUBLIC.
import glob
sql = {f: open(f).read() for f in sorted(glob.glob("sql/extension/0*.sql"))}
every = "\n".join(sql.values())
for name, why in NO_GRAPH_DATA.items():
    if why not in ("write", "maintenance"):
        continue
    sql_names = set()
    for text in sql.values():
        for m in re.finditer(r"AS\s+'MODULE_PATHNAME',\s*'" + name + r"'", text):
            head = text[:m.start()]
            fn = re.findall(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:plexaridb\.)?(\w+)\s*\(", head, re.I)
            if fn:
                sql_names.add(fn[-1])
    if not sql_names:
        bad.append(f"{name}: a write or maintenance entry point with no SQL definition found")
    for sql_name in sorted(sql_names):
        if not re.search(r"REVOKE\s+(EXECUTE|ALL)\s+ON\s+FUNCTION\s+(?:plexaridb\.)?" + sql_name +
                         r"\s*\([^;]*\)\s+FROM\s+PUBLIC\s*;", every, re.I):
            bad.append(f"{name}: {sql_name} writes the store and is not revoked from PUBLIC")
# The node-key readers (tam_keys.c).
def body_of(text, name):
    m = re.search(r"^" + name + r"\s*\([^;{]*\)\s*\{", text, re.M)
    if m is None:
        return None
    i, depth = m.end(), 1
    while depth and i < len(text):
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        i += 1
    return text[m.end() - 1:i]


TK = "src/engine/tam/tam_keys.c"
tk = open(TK).read()
TK_CLASSES = {
    "pdb_node_key": "refuses",
    "pdb_node_key_text": "refuses",
    "pdb_node_key_scan": "token reader",
    "pdb_node_key_scan_text": "token reader",
    "pdb_node_key_scan_eq": "token reader",
    "pdb_node_key_scan_eq_support": "planner support",
    "pdb_node_key_scan_eq_setting": "token reader",
    "pdb_scope_key_eq": "jsonb equality",
    "pdb_scope_key_eq_support": "scope filter support",
    "pdb_scan_token_in": "token input",
    "pdb_scan_token_out": "token output",
}
tk_names = re.findall(r"^PG_FUNCTION_INFO_V1\((\w+)\);", tk, re.M)
for name in tk_names:
    if name not in TK_CLASSES:
        bad.append(f"{TK}: {name} is SQL-callable and not classified")
for name, cls in TK_CLASSES.items():
    body = body_of(tk, name)
    if body is None or name not in tk_names:
        bad.append(f"{TK}: {name} is classified ({cls}) but not defined")
        continue
    if cls == "refuses" and not refuses.search(body):
        bad.append(f"{TK}: {name} reads any node by id and does not call "
                   "gs_refuse_under_row_security()")
    if cls == "token input" and "ereport(ERROR" not in body:
        bad.append(f"{TK}: {name} must raise: no text makes a pdb_scan_token")
    # A support function estimates only the policy pass's call: it reads
    # no row, and declines a join request and a call without the token.
    if cls == "planner support":
        code = re.sub(r"/\*.*?\*/", "", body, flags=re.S)
        for test, what in (("req->is_join ||", "a join request"),
                           ("->consttype != token_type", "a call without the token"),
                           ("!key_relid_is_node(rte->relid)", "a table that is not a store node table"),
                           ("!key_is_policy_value(value)", "a value that reads a column")):
            if test not in code:
                bad.append(f"{TK}: {name} must decline {what}")
    # The Cypher engine's tenant filter: jsonb's = and nothing else, so it
    # admits and refuses exactly the rows = does.
    if cls == "jsonb equality":
        code = re.sub(r"\s+", " ", re.sub(r"/\*.*?\*/", "", body, flags=re.S))
        if code != ("{ PG_RETURN_DATUM(DirectFunctionCall2(jsonb_eq, PG_GETARG_DATUM(0), "
                    "PG_GETARG_DATUM(1))); }"):
            bad.append(f"{TK}: {name} must be jsonb's = and nothing else")
    # Its support is callable on any arguments a role writes: it estimates
    # only the two shapes the engine composes, on a store node table, and
    # resolves no name.
    if cls == "scope filter support":
        code = re.sub(r"/\*.*?\*/", "", body, flags=re.S)
        for test, what in (("req->is_join ||", "a join request"),
                           ("key_is_scan_read(read)", "a read that is not the key rewrite's"),
                           ("like->varattno != PDB_TAM_NODE_PROPS_ATTNO", "a read of another column"),
                           ("!key_relid_is_node(rte->relid)", "a table that is not a store node table"),
                           ("!key_is_policy_value(value)", "a value that reads a column"),
                           ("!OidIsValid(fn_scan)", "an unresolved catalog"),
                           ("like->varlevelsup != 0", "a column of an outer query"),
                           ("(int) like->varno >= req->root->simple_rel_array_size",
                            "a range-table index past the planner's"),
                           ("key->consttype != TEXTOID", "a key that is not text")):
            if test not in code:
                bad.append(f"{TK}: {name} must decline {what}")
        if re.search(r"\bkey_resolve_\w*\(", code):
            bad.append(f"{TK}: {name} resolves names: it must use the OIDs the hook resolved")
for fn, arity in (("pdb_node_key_scan", 3), ("pdb_node_key_scan_text", 3),
                  ("pdb_node_key_scan_eq", 4), ("pdb_node_key_scan_eq_setting", 4)):
    m = re.search(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:plexaridb\.)?" + fn +
                  r"\s*\(([^)]*)\)(.*?);", every, re.S | re.I)
    if m is None:
        bad.append(f"{fn}: no SQL definition found")
        continue
    args = [a.strip() for a in m.group(1).split(",")]
    if len(args) != arity or not args[2].endswith("pdb_scan_token"):
        bad.append(f"{fn}: the planner's reader must take a pdb_scan_token third argument")
    if not re.search(r"\bSTRICT\b", m.group(2), re.I):
        bad.append(f"{fn}: must be STRICT, so a call written in SQL (a NULL token) reads nothing")
m = re.search(r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:plexaridb\.)?pdb_scope_key_eq"
              r"\s*\(([^)]*)\)(.*?);", every, re.S | re.I)
if m is None:
    bad.append("pdb_scope_key_eq: no SQL definition found")
else:
    if not re.search(r"\bSTRICT\b", m.group(2), re.I):
        bad.append("pdb_scope_key_eq: must be STRICT, so a missing key gives NULL as = does")
    if re.search(r"\bLEAKPROOF\b", m.group(2), re.I):
        bad.append("pdb_scope_key_eq: must not be LEAKPROOF: it stays behind a policy's quals as = does")
    if not re.search(r"\bSUPPORT\s+(?:plexaridb\.)?pdb_scope_key_eq_support\b", m.group(2), re.I):
        bad.append("pdb_scope_key_eq: must name pdb_scope_key_eq_support")
# The engine writes its tenant filter with the function, schema-qualified,
# so no function of the name elsewhere stands in for it.
EX = "src/query/cypher/cypher_exec.c"
ex = re.sub(r"/\*.*?\*/", "", open(EX).read(), flags=re.S)
if "\"plexaridb.pdb_scope_key_eq(properties->'tenant_id', \"" not in ex:
    bad.append(f"{EX}: the tenant filter must be written plexaridb.pdb_scope_key_eq(properties->'tenant_id', ...)")
if not re.search(r"char\s*\*q = quote_literal_cstr\(plexaridb_tenant_id\);", ex) or \
        "\"to_jsonb(%s::text))\", q);" not in ex:
    bad.append(f"{EX}: the tenant value must reach the filter through quote_literal_cstr "
               "into to_jsonb(...::text)")
if re.search(r"properties->'tenant_id' = to_jsonb", ex):
    bad.append(f"{EX}: the tenant filter is written with =, which the planner cannot estimate")
tm = re.search(r"CREATE\s+TYPE\s+(?:plexaridb\.)?pdb_scan_token\s*\((.*?)\)\s*;", every, re.S | re.I)
if tm is None:
    bad.append("pdb_scan_token: no full CREATE TYPE found")
elif re.search(r"\b(RECEIVE|SEND)\b", tm.group(1), re.I):
    bad.append("pdb_scan_token: declared with binary I/O; a RECEIVE would make tokens")
if not re.search(r"REVOKE\s+USAGE\s+ON\s+TYPE\s+(?:plexaridb\.)?pdb_scan_token\s+FROM\s+PUBLIC",
                 every, re.I):
    bad.append("pdb_scan_token: USAGE is not revoked from PUBLIC")
mut = body_of(tk, "key_mutator") or ""
built = re.findall(r"makeFuncExpr\(([^,]*),", mut)
if not built or any(re.sub(r"\s+", " ", b).strip() not in
                    ("as_text ? fn_scan_text : fn_scan",) for b in built):
    bad.append(f"{TK}: key_mutator must build only fn_scan / fn_scan_text: {built}")
# The policy pass builds only the comparison call, and only over the quals
# row security put on a range-table entry: anywhere else it would change
# the shape the fast paths match.
pol = body_of(tk, "key_policy_mutator") or ""
built = re.findall(r"makeFuncExpr\(([^,]*),", pol)
if built != ["setting != NULL ? fn_scan_eq_setting : fn_scan_eq"]:
    bad.append(f"{TK}: key_policy_mutator must build only fn_scan_eq or fn_scan_eq_setting: {built}")
if len(re.findall(r"makeFuncExpr\([^,]*\bfn_scan_eq(?:_setting)?\b", tk)) != 1:
    bad.append(f"{TK}: fn_scan_eq or fn_scan_eq_setting is built outside key_policy_mutator")
# The setting form stands for to_jsonb(current_setting(<text>, true))
# exactly: the pass builds it for that shape alone, and the call reads the
# setting as current_setting does, compared by content.
sn = re.sub(r"/\*.*?\*/", "", body_of(tk, "key_setting_name") or "", flags=re.S)
for need, what in (("tj->funcid != F_TO_JSONB", "to_jsonb"),
                   ("cs->funcid != F_CURRENT_SETTING_TEXT_BOOL", "current_setting(text, boolean)"),
                   ("name->consttype != TEXTOID", "a text constant name"),
                   ("!DatumGetBool(missing_ok->constvalue)", "missing_ok true")):
    if need not in sn:
        bad.append(f"{TK}: key_setting_name must match {what} only")
es = re.sub(r"/\*.*?\*/", "", body_of(tk, "pdb_node_key_scan_eq_setting") or "", flags=re.S)
if "GetConfigOptionByName(cname, NULL, true)" not in es or re.search(r"\bGetConfigOption\(", es):
    bad.append(f"{TK}: pdb_node_key_scan_eq_setting must read the setting as current_setting(name, true) does")
if "strcmp(c->setting, now) != 0" not in es:
    bad.append(f"{TK}: pdb_node_key_scan_eq_setting must compare the setting by content")
# The tenant filter's support folds to_jsonb of a text constant and nothing else.
sk = re.sub(r"/\*.*?\*/", "", body_of(tk, "pdb_scope_key_eq_support") or "", flags=re.S)
for need in ("tj->funcid != F_TO_JSONB", "t->consttype != TEXTOID"):
    if need not in sk:
        bad.append(f"{TK}: pdb_scope_key_eq_support must fold only to_jsonb(<text constant>)")
# A sublink's query is not policy text of this level, and the expression
# mutator cannot walk a Query: the pass stops at both.
if not re.search(r"if \(IsA\(node, SubLink\) \|\| IsA\(node, Query\)\)\s*return node;", pol):
    bad.append(f"{TK}: key_policy_mutator must stop at a SubLink and a Query")
quals = body_of(tk, "key_rewrite_policy_quals") or ""
if re.findall(r"key_policy_mutator\(\(Node \*\) ([\w>-]+)", quals) != ["rte->securityQuals"]:
    bad.append(f"{TK}: key_rewrite_policy_quals must apply the policy pass to "
               "rte->securityQuals and nothing else")
if "token" not in mut or "token_type" not in mut:
    bad.append(f"{TK}: key_mutator must pass the token Const")
if "resultRelation" not in mut or "exclRelIndex" not in mut:
    bad.append(f"{TK}: key_mutator must leave the result relation's and the excluded "
               "row's Vars alone")
rq = body_of(tk, "key_rewrite_query") or ""
if not re.search(r"commandType\s*!=\s*CMD_SELECT", rq):
    bad.append(f"{TK}: key_rewrite_query must leave a level that is not a SELECT "
               "unrewritten")

# The readers under a visibility object.
TRV = "src/query/cypher/cypher_exec_traverse.c"
VIS = "src/query/cypher/cypher_visibility.c"
trv = open(TRV).read()
visc = open(VIS).read()
GONE = re.compile(r"if \(!gs\.loaded \|\| \(gs\.seg_count > 0\) != \(mode == GS_FILTERED_SEGMENTS\)\)\s*ereport\(ERROR")
# A filtered reader reads a run the way the statement's gate said: a
# merged copy only from the snapshot's merge for a node the pending edge
# entries may touch, or from the segment merge; it never asks the
# unrestricted overlay or the read scope.
MERGES = {
    "graph_store_view_run_copy(": "mode == GS_FILTERED_OVERLAY && gs_filtered_touched(",
    "gs_segments_apply_full(": "if (mode == GS_FILTERED_SEGMENTS) {",
}
for name in ("graph_store_raw_neighbors_filtered", "graph_store_run_at_filtered"):
    b = body_of(src, name) or ""
    if not re.search(r"if \(vis == NULL\)\s*gs_refuse_under_row_security\(\);", b):
        bad.append(f"{name}: does not raise the shared refusal when it has no visibility object")
    if not GONE.search(b):
        bad.append(f"{name}: does not raise when the base is gone under the statement")
    if "mode = cypher_visibility_store_mode(vis);" not in b:
        bad.append(f"{name}: does not read runs the way the statement's gate said")
    flatb = re.sub(r"\s+", " ", b)
    for call, guard in MERGES.items():
        n = flatb.count(call)
        if n != 1 or flatb.rfind(guard, 0, flatb.find(call)) < 0:
            bad.append(f"{name}: merges a run with {call.rstrip('(')} outside its mode")
    if re.search(r"\b(gs_etouched_use|gs_read_scope|graph_store_\w+_view|gs_rows_for_node\w*)\s*\(", b):
        bad.append(f"{name}: reads through the unrestricted overlay or the read scope")
b = re.sub(r"\s+", " ", body_of(src, "graph_store_ready_filtered") or "")
for need in ("*mode = GS_FILTERED_BASE;", "if (RecoveryInProgress()) return false;", "s->stale", "!gs.loaded",
             "edges_pending = graph_store_delta_edge_count() != 0;",
             "if (gs.seg_count > 0 || graph_store_segments_edge_pending() != 0) { if (edges_pending || !gs_filtered_segments_ready()) return false; *mode = GS_FILTERED_SEGMENTS; return true; }",
             "if (!edges_pending) return true; if (!gs_filtered_overlay_ready()) return false; *mode = GS_FILTERED_OVERLAY;"):
    if need not in b:
        bad.append(f"graph_store_ready_filtered: does not hold {need}")
b = re.sub(r"\s+", " ", body_of(src, "gs_filtered_overlay_ready") or "")
for need in ("if (!graph_store_delta_edges_overlayable()) return false;", "gs_etouched_refresh();",
             "return gs_et.valid && !gs_et.over_cap && !gs_et.unknown_type && (!gs_et.has_props || !gs_et.props_unexempt);"):
    if need not in b:
        bad.append(f"gs_filtered_overlay_ready: does not hold {need}")
# The filtered overlay beside a relationship delete: a pending property
# version of a base edge keeps it closed unless it is that delete's own
# tombstone -- no container, the base holds the edge, a topology delete of
# the edge by the same writer (and, staged, the same command), and no add
# of the id pending anywhere -- and an add of an id the base holds counts
# too.  The flag is the filtered gate's alone: has_props, which every
# other reader asks, stays as it is, and gs_etouched_use (the unrestricted
# overlay the SQL entry points take) reads neither flag and keeps its
# read-scope test.
EXEMPT = {
    "gs_et_shared_tombstone_exempt": (
        "if (!GS_PROPS_IS_TOMBSTONE(p) || !TransactionIdIsValid(p->xid) || !graph_store_edge_index_lookup(p->edge_id, &bpos) || ix == NULL) return false;",
        "if (e->op == DELTA_OP_DEL && e->xid == p->xid) del = true;",
        "return del && !gs_et_edge_add_pending(ix, p->edge_id);"),
    "gs_et_staged_tombstone_exempt": (
        "if (p->op != DELTA_OP_PROPS || p->props != NULL || !graph_store_edge_index_lookup(p->edge_id, &bpos)) return false;",
        "if (gs_staged[ps[q]].op == DELTA_OP_DEL && gs_staged[ps[q]].cid == p->cid) del = true;",
        "return del && !gs_et_edge_add_pending(ix, p->edge_id);"),
    "gs_et_edge_add_pending": (
        "if (ix->ents[pos].e.op == DELTA_OP_ADD) return true;",
        "np = gs_staged_chain(gs_staged_by_edge, gs_staged_next_edge, edge_id, &ps);",
        "add = (gs_staged[ps[q]].op == DELTA_OP_ADD);"),
    "gs_et_shared_unexempt": (
        "!gs_et_shared_tombstone_exempt(ix, &ix->props[i])) return true;",
        "if (ix->ents[i].e.op == DELTA_OP_ADD && ix->ents[i].e.edge_id != 0 && graph_store_edge_index_lookup(ix->ents[i].e.edge_id, &bpos)) return true;",
        "for (i = 0; i < ix->seg_props_count; i++) if (graph_store_edge_index_lookup(ix->seg_props_eids[i], &bpos)) return true;"),
    "gs_et_staged_unexempt": (
        "!gs_et_staged_tombstone_exempt(ix, i)) return true;",
        "else if (e->op == DELTA_OP_ADD && e->edge_id != 0 && graph_store_edge_index_lookup(e->edge_id, &bpos)) return true;"),
}
for name, needs in EXEMPT.items():
    b = re.sub(r"\s+", " ", body_of(src, name) or "")
    for need in needs:
        if need not in b:
            bad.append(f"{name}: does not hold {need}")
UNEXEMPT_READERS = {"gs_filtered_overlay_ready"}
UNEXEMPT_WRITERS = {"gs_etouched_refresh", "gs_etouched_extend", "gs_etouched_extend_staged"}
nocom = re.sub(r"/\*.*?\*/|//[^\n]*", " ", src, flags=re.S)
heads = [(m.start(), m.group(1)) for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", nocom, re.M)]
for m in re.finditer(r"\bgs_et\.props_unexempt\b", nocom):
    own = [n for a, n in heads if a <= m.start()]
    fn = own[-1] if own else "?"
    if fn not in UNEXEMPT_READERS | UNEXEMPT_WRITERS:
        bad.append(f"{fn}: reads props_unexempt, the filtered gate's flag")
# The flag's three writers: the rebuild reads the whole index with its
# fold segments and the whole staging, and empties the flag with the delta;
# each extension reads from where the set left off, before it moves on.
WRITES = {
    "gs_etouched_refresh": ("gs_et.props_unexempt = false;",
                            "gs_et.props_unexempt = gs_et_shared_unexempt(v->ix, 0, 0, true) || gs_et_staged_unexempt(v->ix, 0);"),
    "gs_etouched_extend": ("gs_et.props_unexempt = gs_et_shared_unexempt(ix, gs_et.ix_count, gs_et.ix_props, false);",
                           "gs_et.ix_count = Max(gs_et.ix_count, ix->count);"),
    "gs_etouched_extend_staged": ("gs_et.props_unexempt = gs_et_staged_unexempt(ix, gs_et.staged);",
                                  "gs_et.staged = gs_staged_count;"),
}
for name, (first, after) in WRITES.items():
    b = re.sub(r"\s+", " ", body_of(src, name) or "")
    i, j = b.find(first), b.find(after)
    if i < 0 or j < 0 or (name != "gs_etouched_refresh" and j < i):
        bad.append(f"{name}: does not compute props_unexempt from where the set left off ({first})")
b = re.sub(r"\s+", " ", body_of(src, "gs_etouched_use") or "")
if "if (gs_read_scope()->mode != GS_SCOPE_ALL) return false;" not in b:
    bad.append("gs_etouched_use: does not hold its read-scope test")
if re.search(r"has_props|props_unexempt", b):
    bad.append("gs_etouched_use: reads a property-version flag")
b = re.sub(r"\s+", " ", body_of(src, "graph_store_edge_touched_indices") or "")
if "if (gs_et.over_cap || gs_et.has_props) return false;" not in b:
    bad.append("graph_store_edge_touched_indices: does not hold its pending-version refusal")
b = re.sub(r"\s+", " ", body_of(src, "gs_filtered_segments_ready") or "")
for need in ("if (e->op == DELTA_OP_PROPS) return false;",
             "(e->edge_type < 0 || e->edge_type >= gs.header->edge_type_count)) return false;"):
    if need not in b:
        bad.append(f"gs_filtered_segments_ready: does not hold {need}")
b = re.sub(r"\s+", " ", body_of(src, "gs_filtered_touched") or "")
for need in ("if (!graph_store_delta_edges_overlayable()) ereport(ERROR,", "gs_etouched_refresh();",
             "if (!gs_et.valid || gs_et.over_cap) return true;"):
    if need not in b:
        bad.append(f"gs_filtered_touched: does not hold {need}")
b = re.sub(r"\s+", " ", body_of(re.sub(r"/\*.*?\*/", "", visc, flags=re.S), "cypher_visibility_store_mode") or "")
if "return (vis->ready_known && vis->ready) ? vis->store_mode : GS_FILTERED_BASE;" not in b:
    bad.append(f"{VIS}: cypher_visibility_store_mode answers a mode the store did not give")
b = re.sub(r"\s+", " ", body_of(re.sub(r"/\*.*?\*/", "", visc, flags=re.S), "cypher_visibility_store_base_alone") or "")
if "return cypher_visibility_store_ready(vis) && vis->store_mode == GS_FILTERED_BASE;" not in b:
    bad.append(f"{VIS}: cypher_visibility_store_base_alone admits a store with pending edge entries or segments")

_owner_index = {}

def owner_index(text):
    """Where each name is called in a file (comments left out), and where
    each function opens in it; worked out once per file."""
    got = _owner_index.get(id(text))
    if got is None or got[0] is not text:
        bare = re.sub(r"/\*.*?\*/|//[^\n]*", " ", text, flags=re.S)
        heads = [(m.start(), m.group(1))
                 for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", bare, re.M)]
        calls = {}
        for m in re.finditer(r"\b(\w+)\s*\(", bare):
            calls.setdefault(m.group(1), []).append(m.start())
        got = (text, calls, [a for a, _ in heads], [n for _, n in heads])
        _owner_index[id(text)] = got
    return got[1:]

def owners(text, call):
    """The functions that call `call`; a comment naming it is not a call."""
    calls, starts, names = owner_index(text)
    out = []
    for at in calls.get(call, ()):
        k = bisect.bisect_right(starts, at)
        if k and names[k - 1] != call:
            out.append(names[k - 1])
    return out

# an SQL-callable algorithm's entry under row security -> every relation
# its SQL form reads, each of which it checks SELECT on
ALGORITHM_CALLS = {
    "pagerank_under_row_security": {"pdb_nodes", "pdb_edges"},
    "cc_compute": {"pdb_nodes", "pdb_edges"},
    "pdb_label_propagation_communities": {"pdb_nodes", "pdb_edges"},
    "pdb_betweenness_centrality": {"pdb_nodes", "pdb_edges"},
    "pdb_closeness_centrality": {"pdb_nodes", "pdb_edges"},
    "pdb_node_triangle_count": {"pdb_nodes", "pdb_edges"},
    "pdb_clustering_coefficient": {"pdb_nodes", "pdb_edges"},
    "pdb_global_clustering_coefficient": {"pdb_nodes", "pdb_edges"},
    "pdb_k_core": {"pdb_nodes", "pdb_edges"},
    "pdb_core_numbers": {"pdb_nodes", "pdb_edges"},
    "pdb_triangle_count_typed": {"pdb_edges_undirected"},
}
# the entry point's runner, which computes over the masks
ALGORITHM_RUNNERS = {"pagerank_under_row_security": "pagerank_masked_run",
                     "cc_compute": "cc_masked_run",
                     "pdb_label_propagation_communities": "lpa_masked_run",
                     "pdb_betweenness_centrality": "centrality_masked_run",
                     "pdb_closeness_centrality": "centrality_masked_run",
                     "pdb_node_triangle_count": "view_masked_run",
                     "pdb_clustering_coefficient": "view_masked_run",
                     "pdb_global_clustering_coefficient": "view_masked_run",
                     "pdb_k_core": "view_masked_run",
                     "pdb_core_numbers": "view_masked_run",
                     "pdb_triangle_count_typed": "tri_typed_masked_run"}
# the file each entry point is in
ALGORITHM_FILES = {"cc_compute": "src/engine/algorithms/structure/connected_components.c",
                   "pdb_label_propagation_communities": "src/engine/algorithms/community/label_propagation.c",
                   "pdb_k_core": "src/engine/algorithms/optimization/k_core.c",
                   "pdb_core_numbers": "src/engine/algorithms/optimization/k_core.c"}
# the masked view: built only by these runners under the gate, its reads
# only by the view
VIEW_BUILDERS = {("src/engine/algorithms/community/label_propagation.c", "lpa_masked_run"),
                 ("src/engine/storage/graph_analytics.c", "view_masked_run")}
GV = "src/engine/storage/graphview.c"
MASKED_VIEW_READS = {"graph_store_masked_neighbors", "graph_store_masked_all_nodes",
                     "graph_store_masked_total_neighbors", "graph_store_masks_prepare"}
# the kernels that take masks, each checking them first; a parallel one asks
# every type verdict before its workers start (gs_masks_resolve_types)
MASKED_KERNELS = {"gs_pagerank_gds", "graph_store_components_compute", "graph_store_triangle_count_typed",
                  "graph_store_closeness_compute", "graph_store_betweenness_compute_sampled"}
PARALLEL_KERNELS = {"graph_store_components_compute", "graph_store_closeness_compute",
                    "graph_store_betweenness_compute_sampled", "graph_store_triangle_count_typed"}
ALGO_ENTRY_FILES = {}
for _fn in ALGORITHM_CALLS:
    ALGO_ENTRY_FILES.setdefault(ALGORITHM_FILES.get(_fn, "src/engine/storage/graph_analytics.c"), set()).add(_fn)
# function -> the tier it is
FILTERED_READERS = {
    "native_chain_dfs": "the plain native chain",
    "lw_run_at": "the level search and its closed-walk proof",
    "exec_expand_inner": "the one-hop loop",
    "exec_var_expand_input": "the plain walk",
}
FILTER_ASKERS = {"native_chain_eligible", "try_native_chain", "try_multihop_collapse",
                 "exec_expand_inner", "try_varexpand_level_bfs", "exec_var_expand_input"}
for call in ("graph_store_raw_neighbors_filtered", "graph_store_run_at_filtered"):
    for own in owners(trv, call):
        if own not in FILTERED_READERS:
            bad.append(f"{TRV}: {own} calls {call}: not a listed reader under a visibility object")
    for f in glob.glob("src/**/*.c", recursive=True):
        if f not in (TRV, sys.argv[1]) and re.search(r"\b" + call + r"\s*\(", open(f, errors="replace").read()):
            bad.append(f"{f}: calls {call}: the filtered readers are the Cypher tiers' alone")
# function -> why it asks: it reads nothing from the store, and only steps
# aside for a tier that does
FILTER_DECLINERS = {
    "try_scan_expand_fusion": "leaves an un-limited hop to the one-hop loop",
}
for own in owners(trv, "native_filter"):
    if own not in FILTER_ASKERS and own not in FILTER_DECLINERS:
        bad.append(f"{TRV}: {own} asks native_filter: not a listed tier")
for name in FILTER_DECLINERS:
    body = body_of(trv, name) or ""
    if not re.search(r"native_filter\s*\(\s*ctx\s*\)\s*!=\s*NULL[^;{]*\)\s*return\s+NULL\s*;", body, re.S):
        bad.append(f"{TRV}: {name} asks native_filter for something other than declining")
    if len(re.findall(r"\bnative_filter\s*\(", body)) != 1 or "cypher_visibility_node(" in body:
        bad.append(f"{TRV}: {name} is listed as only declining, and uses the visibility object")
for name in ("native_chain_dfs", "lw_edge_hidden", "exec_expand_inner", "exec_var_expand_input",
             "try_varexpand_level_bfs", "try_native_chain"):
    if "cypher_visibility_node(" not in (body_of(trv, name) or ""):
        bad.append(f"{TRV}: {name} reads under a visibility object and judges no node")
for f in glob.glob("src/**/*.c", recursive=True):
    t = open(f, errors="replace").read()
    if f != VIS and re.search(r"\bgraph_store_ready_filtered\s*\(", t) and f != sys.argv[1]:
        bad.append(f"{f}: asks graph_store_ready_filtered: cypher_visibility_store_ready asks once a statement")
    if f != "src/query/cypher/cypher_exec.c" and f != VIS and re.search(r"\bcypher_visibility_build\s*\(", t):
        bad.append(f"{f}: builds a visibility object: cypher_exec_visibility builds the statement's one")
if len(re.findall(r"\bvis_admitted\+\+", visc)) != 1 or \
        not re.search(r"if \(visible\)\s*vis_admitted\+\+;", visc):
    bad.append(f"{VIS}: the session's tally counts a node the filters hid")
chain = body_of(trv, "native_chain_dfs") or ""
if not re.search(r"if \(st->vis == NULL && --st->scans_left < 0\)", chain) or \
        len(re.findall(r"--st->scans_left", chain)) != 2 or \
        chain.find("cypher_visibility_node(") > chain.rfind("--st->scans_left"):
    bad.append(f"{TRV}: native_chain_dfs charges its scan budget for an entry before it is judged")
# The walk shapes beside the plain ones.  The chain under an object runs
# forward, bounded or walked back from its terminals, never split at a meet
# or closed; its direction is chosen from rows the caller sees (its anchors
# and the terminals the seed query returns), not the fan-out probes, which
# count hidden entries; every seed is judged before it is walked from.
tnc = re.sub(r"\s+", " ", body_of(trv, "try_native_chain") or "")
if "if (nc_vis != NULL) { if (meet_k > 0 || is_closure) return false; }" not in tnc:
    bad.append(f"{TRV}: try_native_chain serves a meet split or a closure under a visibility object")
if "if (nc_vis != NULL) go_forward = (hash_get_num_entries(src_id_hash) < (long) nseeds); else {" not in tnc:
    bad.append(f"{TRV}: try_native_chain prices a restricted caller's direction from the store's fan-out")
if len(re.findall(r"if \(st\.vis != NULL && !cypher_visibility_node\(st\.vis, st\.vis_view, seeds\[p\]\)\) continue;", tnc)) != 3:
    bad.append(f"{TRV}: try_native_chain walks from a seed it has not judged")
# the epoch that licenses the chain's columns is read by the server for a
# caller the tenant grant does not let read it, never by a statement of the
# caller's that raises where the SQL form returns rows
ep = re.sub(r"\s+", " ", body_of(trv, "native_hot_epoch_fresh") or "")
i_acl = ep.find("if (pg_class_aclcheck(epoch_rel, GetUserId(), ACL_SELECT) != ACLCHECK_OK) {")
i_spi = ep.find("SPI_execute(")
if i_acl < 0 or i_spi < 0 or i_acl > i_spi or "table_beginscan(rel, GetActiveSnapshot(), 0, NULL)" not in ep:
    bad.append(f"{TRV}: native_hot_epoch_fresh reads the epoch as a caller that may not")
# the walk's paths and relationship lists are fetched by the statement the
# policies apply to, from the relationship view: never by heap TID from the
# topology table under an object
vx = re.sub(r"\s+", " ", body_of(trv, "exec_var_expand_input") or "")
if "tid_arm = plexaridb_trail_fetch_by_tid && !dfs_use_spi_neighbors && dfs_vis == NULL &&" not in vx:
    bad.append(f"{TRV}: exec_var_expand_input fetches a restricted caller's path relationships by TID")
# an untyped hop names each relationship by its own type in the base's
# table, and leaves a name that may have been cut to the SQL form
ex = re.sub(r"\s+", " ", body_of(trv, "exec_expand_inner") or "")
if "else if (gai_vis != NULL && exp->edge_slot >= 0) {" not in ex or \
        "if (etype_str == NULL || etype_str[0] == '\\0' || strnlen(etype_str, 64) >= 63) { gai_batch_failed = true; break; }" not in ex:
    bad.append(f"{TRV}: exec_expand_inner names an untyped hop's relationship by a name it has not checked")

# The object is judged for the current user and no other identity: that is
# what lets it serve a role the session switched to.  The build keeps its
# declines for a frame running as another user and for a changed session
# user, and nothing in the file reads the session, authenticated or outer
# user beyond that one test.
code = re.sub(r"/\*.*?\*/", "", visc, flags=re.S)
build = re.sub(r"\s+", " ", body_of(code, "cypher_visibility_build") or "")
guard = [g for g in re.findall(r"if \(((?:(?!\) return NULL;).)*)\) return NULL;", build)
         if "GetAuthenticatedUserId" in g]
guard = [t.strip() for t in guard[0].split("||")] if len(guard) == 1 else []
for need in ("InLocalUserIdChange()", "InSecurityRestrictedOperation()",
             "GetSessionUserId() != GetAuthenticatedUserId()", "IsParallelWorker()"):
    if need not in guard:
        bad.append(f"{VIS}: cypher_visibility_build does not decline on {need}")
if "if (!OidIsValid(types_id) || check_enable_rls(types_id, InvalidOid, true) != RLS_NONE) return NULL;" not in build or \
        'types_id = pdb_relid("pdb_edge_types");' not in build:
    bad.append(f"{VIS}: cypher_visibility_build does not decline on row security over pdb_edge_types")
# a verdict or an object kept from one statement to the next is the user's
# it was judged for, and no other's
flat = re.sub(r"\s+", " ", code)
if "if (vis_edges.valid && vis_edges.user == user) return &vis_edges;" not in flat:
    bad.append(f"{VIS}: the relationship rules' verdict is reused for another user")
if not re.search(r"vis_check_user\(const GsVisibility \*vis\) \{ if \(vis->user != GetUserId\(\)\) ereport\(ERROR,", flat):
    bad.append(f"{VIS}: vis_check_user does not refuse another user")
if len(re.findall(r"\bGetSessionUserId\b", code)) != 1 or \
        len(re.findall(r"\bGetAuthenticatedUserId\b", code)) != 1 or \
        re.search(r"\b(GetOuterUserId|pdb_identity_switched|GetCurrentRoleId)\b", code):
    bad.append(f"{VIS}: reads an identity other than the current user's")

# Nothing a policy holds is evaluated when the filter is built: PostgreSQL
# evaluates a part only at a row that reaches it, so a part evaluated early
# could raise where the SQL form returns rows.  The fold puts a Param in
# place of each part that reads no column, evaluated at the first row that
# asks (vis_part_fetch); a sub-select runs only in a subtransaction whose
# error declines the build.
fold = re.sub(r"\s+", " ", body_of(code, "vis_fold_mutator") or "")
sub = re.sub(r"\s+", " ", body_of(code, "vis_sublink_value") or "")
if re.search(r"\b(evaluate_expr|eval_const_expressions|ExecEvalExpr\w*|ExecInitExpr\w*)\s*\(", fold) or \
        "p->paramkind = PARAM_EXTERN;" not in fold or \
        re.search(r"\bevaluate_expr\s*\(", code):
    bad.append(f"{VIS}: vis_fold_mutator evaluates a part when the filter is built")
evals = [n for n in owners(code, "ExecEvalExprSwitchContext") + owners(code, "ExecEvalExpr")]
if set(evals) != {"vis_part_fetch"}:
    bad.append(f"{VIS}: a part is evaluated outside vis_part_fetch: {sorted(set(evals))}")
if len(re.findall(r"\bvis_sublink_run\s*\(", code)) != 2 or \
        not re.search(r"BeginInternalSubTransaction\(NULL\); MemoryContextSwitchTo\(mcxt\); PG_TRY\(\); \{ ran = vis_sublink_run\(", sub):
    bad.append(f"{VIS}: a policy's sub-select runs outside a subtransaction")

# The edge rules the matcher accepts are the generator's own texts: one
# that drifts is no longer recognised, and every restricted read declines.
gen = re.sub(r"\s+", " ", open("sql/extension/010_sql_functions.sql").read())
gen = re.sub(r"' '", "", gen)       # one literal written as adjacent pieces
rules = dict(re.findall(r"static const char \*const (vis_rule_\w+) =((?:\s*\"[^\"]*\")+);", visc))
for want in ("vis_rule_endpoints", "vis_rule_payload", "vis_rule_types", "vis_rule_types_deny"):
    text = re.sub(r"\s+", " ", "".join(re.findall(r"\"([^\"]*)\"", rules.get(want, "")))).strip()
    if not text:
        bad.append(f"{VIS}: {want} is not defined")
    elif text not in gen:
        bad.append(f"{VIS}: {want} is not a rule pdb_enable_rls writes (sql/extension/010_sql_functions.sql)")

# The two scope functions the generated rules call are the only
# functions of the extension's schema the walk will run, and it admits them
# only as the extension's own C functions: one a role made in the schema in
# their place would run user code in the middle of the walk.
fnoid = re.sub(r"\s+", " ", body_of(visc, "vis_scope_fn_oid") or "")
if not all(k in fnoid for k in ("prolang == ClanguageId",
                                 "getExtensionOfObject(ProcedureRelationId, fn) != ext")):
    bad.append(f"{VIS}: vis_scope_fn_oid admits a scope function without checking that it "
               "is the extension's own C function")
for name in ("vis_scope_names_oid", "vis_scope_unset_oid"):
    if "vis_scope_fn_oid(" not in (body_of(visc, name) or ""):
        bad.append(f"{VIS}: {name} finds its function other than through vis_scope_fn_oid")

# Counts and whole-graph algorithms under row security.
AGG = "src/query/cypher/cypher_exec_agg.c"
GA = "src/engine/storage/graph_analytics.c"
agg = open(AGG).read()
ga = open(GA).read()
cnt = re.sub(r"\s+", " ", body_of(agg, "try_count_scan_pushdown") or "")
m = re.search(r"struct GsVisibility \*vis = cypher_exec_visibility\(ctx\);(.*?return count_result_row\(agg, ctx, [^;]*\));", cnt)
if m is None or not all(k in m.group(1) for k in (
        "vis != NULL", "graph_store_node_tally_ready_filtered(vis)",
        "cypher_visibility_label(vis, scan->label, &visible)", "visible ? cnt : 0")):
    bad.append(f"{AGG}: try_count_scan_pushdown serves a count under row security without "
               "the object, the tally's licence and the object's verdict on the label")
for f in glob.glob("src/**/*.c", recursive=True):
    t = open(f, errors="replace").read()
    for call, allowed in (("graph_store_node_tally_ready_filtered", {AGG: {"try_count_scan_pushdown",
                                                                           "count_edge_type_masked"}}),
                          ("gs_visibility_masks_by_verdict", {AGG: {"count_edge_type_masked"}}),
                          ("graph_store_masked_type_count", {AGG: {"count_edge_type_masked"}}),
                          ("count_edge_type_masked", {AGG: {"try_count_edge_type_pushdown"}}),
                          ("graph_store_pagerank_filtered", {GA: set(ALGORITHM_RUNNERS.values())}),
                          ("algo_under_row_security", ALGO_ENTRY_FILES),
                          ("gs_visibility_masks", {GA: {"algo_masked_run"}}),
                          ("graph_store_node_groups_count_filtered", {AGG: {"try_count_scan_pushdown"}}),
                          ("cypher_visibility_with_call", {GA: {"algo_under_row_security",
                                                                "algo_view_under_row_security"}})):
        if f == sys.argv[1] or f == VIS:
            continue
        for own in owners(t, call):
            if own not in allowed.get(f, set()):
                bad.append(f"{f}: {own} calls {call}: not a listed reader under row security")
GROUP_READERS = {
    "graph_store_node_groups_ready": {"graph_store_node_groups_count_filtered", "gs_visibility_masks_build"},
    "cypher_visibility_groups": {"graph_store_node_groups_count_filtered", "gs_visibility_masks_build"},
    "graph_store_node_group_of": {"gs_visibility_masks_build"},
    "graph_store_node_group": {"vis_fill_group", "graph_store_node_groups_count_filtered"},
}
for f in glob.glob("src/**/*.c", recursive=True):
    t = open(f, errors="replace").read()
    for call, allowed in GROUP_READERS.items():
        for own in owners(t, call):
            if own not in allowed:
                bad.append(f"{f}: {own} calls {call}: not a listed reader of the node groups")
tr = re.sub(r"\s+", " ", body_of(src, "graph_store_node_tally_ready_filtered") or "")
for need in ("if (vis == NULL) gs_refuse_under_row_security();", "gs_node_epoch_fresh()",
             "gs.loaded_build_time < snapshot_floor", "gs_refresh_if_stale();"):
    if need not in tr:
        bad.append(f"graph_store_node_tally_ready_filtered: does not hold {need}")
lab = re.sub(r"\s+", " ", body_of(code, "cypher_visibility_label") or "")
for need in ("if (!vis->policies_only && vis->ctx->scope_tenant) return false;",
             # node_type is vouched for here alone: the label verdict stands
             # only for clean types, whose nodes have node_labels = {node_type}
             "VisLabelsRef r = {vis->labels_att, 0, vis->type_col};",
             "if (vis->quals_expr != NULL && vis_labels_only_walker(vis->quals_expr, &r)) return false;",
             "return vis_judge_built_rows(vis, vis_fill_label, (void *) label, 1, visible);"):
    if need not in lab:
        bad.append(f"{VIS}: cypher_visibility_label does not hold {need}")
jb = re.sub(r"\s+", " ", body_of(code, "vis_judge_built_rows") or "")
if not re.search(r"BeginInternalSubTransaction\(NULL\); MemoryContextSwitchTo\(mcxt\); PG_TRY\(\); \{[^}]*verdict = vis_judge_row\(vis, slot\);", jb):
    bad.append(f"{VIS}: vis_judge_built_rows does not judge in a subtransaction")
# The node groups: the verdict per group, the walker's one key, the
# groups' own licence, and every reader of the section.
grp = re.sub(r"\s+", " ", body_of(code, "cypher_visibility_groups") or "")
# a group's labels do not fix a node's type: node_type is not vouched for
for need in ("VisLabelsRef r = {vis->labels_att, vis->props_att, 0};",
             "if (vis->quals_expr != NULL && vis_labels_only_walker(vis->quals_expr, &r)) return false;",
             "return vis_judge_built_rows(vis, vis_fill_group, (void *) groups, n, visible);"):
    if need not in grp:
        bad.append(f"{VIS}: cypher_visibility_groups does not hold {need}")
# Membership policies.  A correlated EXISTS becomes a set test only where
# the policy reaches it through AND and OR alone (there the set test's null
# where the EXISTS is false cannot make the policy true); the node's side
# of a set test is one that cannot raise; a user's function is let through
# to be inlined only when STABLE SQL with no SECURITY DEFINER or SET clause;
# a set is read into a receiver capped at work_mem.
pos = re.sub(r"\s+", " ", body_of(code, "vis_positive_mutator") or "")
for need in ("if (is_andclause(node) || is_orclause(node))",
             "Node *any = vis_exists_as_any((SubLink *) node, w);"):
    if need not in pos:
        bad.append(f"{VIS}: vis_positive_mutator does not hold {need}")
if len(re.findall(r"\bvis_exists_as_any\(", code)) != 2:
    bad.append(f"{VIS}: vis_exists_as_any is called other than from vis_positive_mutator")
for fn, needs in (
        ("vis_exists_as_any", ("vis_operand_cannot_raise(lo, w->rel, w->cols, w->ncols, 0)",
                               "q->limitCount != NULL", "q->hasAggs", "func_strict(funcid)",
                               "contain_vars_of_level((Node *) nq, 1)")),
        ("vis_any_operand", ("vis_operand_cannot_raise(linitial(op->args), rel, cols, ncols, 0)",
                             "pm->paramkind != PARAM_SUBLINK", "func_strict(op->opfuncid)")),
        ("vis_inlinable", ("p->prolang == SQLlanguageId", "p->provolatile == PROVOLATILE_STABLE",
                           "!p->prosecdef", "heap_attisnull(tup, Anum_pg_proc_proconfig, NULL)",
                           "vis_may_execute(fn)")),
        ("vis_dest_receive", ("if (d->bytes > d->cap)",)),
        ("vis_func_ok", ("vis_may_execute(fn)",)),
        # a scan's node by id read by the filter: counted before the read
        # (a hidden id and an absent one move it alike), the caller's own
        # verdict, the label after it
        ("cypher_visibility_fetch_node", ("vis_check_user(vis); vis_anchor_reads++;",
                                          "if (vis_judge_row(vis, slot))",
                                          "bool has_label = (label == NULL);"))):
    b = re.sub(r"\s+", " ", body_of(code, fn) or "")
    for need in needs:
        if need not in b:
            bad.append(f"{VIS}: {fn} does not hold {need}")
# The native chain reads its survivors' rows directly under row security
# only on the filter's word, proved again from the filter's memo: every node
# admitted, an edge's two ends admitted and no type rule, the base runs only;
# only the chain's record fetches pass the filter, and the keyed reader and
# the other fetches never do.
TR = "src/query/cypher/cypher_exec_traverse.c"
tr_src = open(TR).read()
nj = re.sub(r"\s+", " ", body_of(tr_src, "native_fetch_judged") or "")
for need in ("cypher_visibility_store_mode(vis) != GS_FILTERED_BASE",
             "if (ends == NULL || !cypher_visibility_types_open(vis))",
             "if (!cypher_visibility_node_admitted(vis, ends[i]))",
             "if (!cypher_visibility_node_admitted(vis, ids[i]))"):
    if need not in nj:
        bad.append(f"{TR}: native_fetch_judged does not hold {need}")
calls = re.findall(r"native_fetch_props\(([^;]*)\);", tr_src)
judged_calls = [c for c in calls if "st.vis" in c]
other = [c for c in calls if "st.vis" not in c and not c.rstrip().endswith("NULL, NULL")]
if len(judged_calls) != 4 or other:
    bad.append(f"{TR}: native_fetch_props takes the filter from the chain's four record fetches alone, NULL elsewhere")
if "native_fetch_direct_ok(false, false)" not in tr_src:
    bad.append(f"{TR}: the keyed reader must ask native_fetch_direct_ok without the filter's word")
CE = "src/query/cypher/cypher_exec.c"
ce = re.sub(r"\s+", " ", open(CE).read())
for need in ("if (effective_id_filter >= 0 && row_security &&",
             "got = cypher_visibility_fetch_node(vis, view, effective_id_filter, scan_label,"):
    if need not in ce:
        bad.append(f"{CE}: the scan's read of a node by id under the filter does not hold {need}")
gk = re.sub(r"\s+", " ", body_of(code, "vis_group_key_read") or "")
for need in ("r->props_att == 0", "v->varattno != r->props_att", "c->constisnull",
             "strcmp(TextDatumGetCString(c->constvalue), VIS_GROUP_KEY) == 0"):
    if need not in gk:
        bad.append(f"{VIS}: vis_group_key_read does not hold {need}")
for want in (r'#define VIS_JSONB_FIELD_OP 3211\b', r'#define VIS_JSONB_FIELD_TEXT_OP 3477\b',
             r'#define VIS_GROUP_KEY "tenant_id"'):
    if not re.search(want, visc):
        bad.append(f"{VIS}: the group walker's operators or key are not {want}")
# the walker's key is the one the section holds
bg = body_of(src, "gs_build_node_groups") or ""
keys = set(re.findall(r'getKeyJsonValueFromContainer\([^,]*,\s*"(\w+)"', bg))
if keys != {"tenant_id"}:
    bad.append(f"graph_store.c: gs_build_node_groups keys its groups by {sorted(keys)}, the walker vouches for tenant_id")
gr = re.sub(r"\s+", " ", body_of(src, "graph_store_node_groups_ready") or "")
for need in ("if (vis == NULL) gs_refuse_under_row_security();",
             "if (!graph_store_node_tally_ready_filtered(vis)) return false;",
             "if (RecoveryInProgress()) return false;", "gs.seg_count > 0",
             "if (gs_staged_count != gs_staged_edge_count) return false;",
             "LWLockAcquire(s->lock, LW_SHARED);",
             "s->last_build_time == gs.loaded_build_time && s->count == s->edge_count;"):
    if need not in gr:
        bad.append(f"graph_store_node_groups_ready: does not hold {need}")
gc = re.sub(r"\s+", " ", body_of(src, "graph_store_node_groups_count_filtered") or "")
for need in ("if (vis == NULL || !graph_store_node_groups_ready(vis)) return false;",
             "if (!has) continue; reached[nk] = g;",
             "ok = nk == 0 || cypher_visibility_groups(vis, reached, nk, visible);",
             "if (visible[k]) total += counts[k];", "if (!ok) return false;",
             "built = gs.loaded_build_time;", "if (gs.loaded_build_time != built) ok = false;"):
    if need not in gc:
        bad.append(f"graph_store_node_groups_count_filtered: does not hold {need}")
gi = re.sub(r"\s+", " ", body_of(src, "gs_node_groups_invalid") or "")
for need in ("if (m.count <= 0 || m.count > node_count)", "(m.tenant_len != -1 && m.tenant_len < 8)",
             "m.key_off > bytes ||", "(int64) m.labels_len > bytes - m.key_off ||",
             "(int64) Max(m.tenant_len, 0) > bytes - m.key_off - (int64) m.labels_len)",
             "if (m.count > (int64) node_count - total)"):
    if need not in gi:
        bad.append(f"graph_store.c: gs_node_groups_invalid does not bound {need}")
if "MemoryContextReset(rowcxt);" not in jb or "CHECK_FOR_INTERRUPTS();" not in jb:
    bad.append(f"{VIS}: vis_judge_built_rows holds every row's memory or ignores a cancel")
go = re.sub(r"\s+", " ", body_of(src, "graph_store_node_group_of") or "")
if "if (g < 0 || g >= gs.node_group_count) ereport(ERROR," not in go:
    bad.append("graph_store_node_group_of: answers for a group id the section does not hold")
if "graph_store_node_groups_count_filtered(vis, scan->label, &cnt)" not in cnt:
    bad.append(f"{AGG}: try_count_scan_pushdown counts by group without the object")
lw = re.sub(r"\s+", " ", body_of(code, "vis_labels_only_walker") or "")
if "if (IsA(node, Var)) return true;" not in lw:
    bad.append(f"{VIS}: vis_labels_only_walker admits a column read no operator vouches for")
pr = re.sub(r"\s+", " ", body_of(src, "gs_visibility_masks_build") or "")
for need in ("if (vis == NULL) return NULL;",
             "m->node_mask[i] = cypher_visibility_node(vis, view, gs.node_ids[i]) ? 1 : 0;",
             "if (t > 0 && t < gs.header->node_type_count && gs.node_type_clean[t])",
             "type_verdict[t] = !cypher_visibility_label(vis, name, &visible) ? 3",
             "type_verdict[t] != 3) m->node_mask[i] = type_verdict[t] == 1 ? 1 : 0;",
             "groups_ok = graph_store_node_groups_ready(vis); if (!groups_ok && gs.loaded_build_time != built) return NULL;",
             "if (cypher_visibility_groups(vis, all, ng, visible)) { group_verdict = palloc_extended(Max(ng, 1), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO); for (g = 0; g < ng; g++) group_verdict[g] = visible[g] ? 1 : 2; }",
             "if (!gs.loaded || gs.header == NULL || gs.seg_count > 0 || gs.loaded_build_time != built) return NULL;",
             "m->node_mask[i] = group_verdict[graph_store_node_group_of(i)] == 1 ? 1 : 0;",
             "m->type_ok = types_open ? NULL : palloc0(32768);",
             "m->all = admitted == node_count && types_open;"):
    if need not in pr:
        bad.append(f"gs_visibility_masks: does not hold {need}")
# the build that judges no node on its own row gives up before it would
if not re.search(r"else if \(!per_node\) \{[^{}]*gs_visibility_masks_free\(m\); return NULL; \} "
                 r"else m->node_mask\[i\] = cypher_visibility_node\(", pr):
    bad.append("gs_visibility_masks_build: judges a node on its own row for a caller that asked for "
               "group and label verdicts alone")
for fn, call in (("gs_visibility_masks", "return gs_visibility_masks_build(vis, true);"),
                 ("gs_visibility_masks_by_verdict", "return gs_visibility_masks_build(vis, false);")):
    if call not in re.sub(r"\s+", " ", body_of(src, fn) or ""):
        bad.append(f"{fn}: does not hold {call}")
# the typed count: checked before and after its walk, never raising for a
# changed base, the type's verdict asked before the walk, each
# relationship once at its outgoing entry, both ends admitted
tc = re.sub(r"\s+", " ", body_of(src, "graph_store_masked_type_count") or "")
first = re.search(r"\*count = 0; if \(!gs_masks_check\(m, NULL\)\) return false;", tc)
if first is None:
    bad.append("graph_store_masked_type_count: takes masks without checking them first (gs_masks_check)")
# in this order: the type's verdict asked, then the walk, then the check
at = first.end() if first else 0
for need in ("gs_masks_resolve_type(m, type_id);",
             "if (!m->all && m->type_ok != NULL && m->type_ok[type_id] != 1) return gs_masks_check(m, NULL);",
             "for (i = 0; i < m->node_count; i++) {",
             "if (!gs_masks_node(m, i)) continue;",
             "if (gs.neighbor_dirs[j] != 0 || gs.neighbor_types[j] != type_id) continue;",
             "if (w >= 0 && w < m->node_count && gs_masks_node(m, w)) n++; } }",
             "if (!gs_masks_check(m, NULL)) return false; *count = n; return true;"):
    i = tc.find(need, at)
    if i < 0:
        bad.append(f"graph_store_masked_type_count: does not hold, in its order, {need}")
        break
    at = i
if "gs_masks_require" in tc or "ereport(" in tc or "elog(" in tc:
    bad.append("graph_store_masked_type_count: raises; a changed base must be the SQL form's to answer")
# its one caller: the gates, in order, before the masks
ce = re.sub(r"\s+", " ", body_of(re.sub(r"/\*.*?\*/", "", agg, flags=re.S), "count_edge_type_masked") or "")
# the licence, the type's id and the labels' proof are read again after the
# masks, so each is of the base the kernel then finds the masks to be of
order = ["if (!plexaridb_expand_csr_topology || pdb_gds_projection_in_force || RecoveryInProgress() || "
         "pdb_ctx_graph(ctx) != 1) return NULL;",
         "vis = cypher_exec_visibility(ctx);",
         "if (vis == NULL || !cypher_visibility_store_base_alone(vis) || "
         "!graph_store_node_tally_ready_filtered(vis)) return NULL;",
         "if (src_label == NULL || dst_label == NULL) return NULL;",
         "m = gs_visibility_masks_by_verdict(vis); if (m == NULL) return NULL;",
         "counted = graph_store_node_tally_ready_filtered(vis) && "
         "(tid = graph_store_get_edge_type_id(exp->edge_types[0])) >= 0 && "
         "count_endpoint_label_implied(exp->edge_types[0], exp->direction == CYP_REL_LEFT, src_label) && "
         "count_endpoint_label_implied(exp->edge_types[0], exp->direction == CYP_REL_RIGHT, dst_label) && "
         "graph_store_masked_type_count(m, tid, &cnt);",
         "if (!counted) return NULL;", "return count_result_row(agg, ctx, cnt);"]
at = 0
for need in order:
    i = ce.find(need, at)
    if i < 0:
        bad.append(f"{AGG}: count_edge_type_masked does not hold, in its order, {need}")
        break
    at = i
if "gs_visibility_masks(" in ce:
    bad.append(f"{AGG}: count_edge_type_masked builds masks that judge nodes on their own rows")
te = re.sub(r"\s+", " ", body_of(agg, "try_count_edge_type_pushdown") or "")
i = te.find("if (cypher_exec_scope_active(ctx) || pdb_row_security_restricts()) "
            "return count_edge_type_masked(agg, exp, scan, ctx);")
j = te.find("graph_store_edge_type_edge_count(")
if i < 0 or j < 0 or i > j:
    bad.append(f"{AGG}: try_count_edge_type_pushdown reads the count by type before it asks whether the "
               "caller is restricted")
sl = re.sub(r"\s+", " ", body_of(src, "gs_masks_slot") or "")
for need in ("if (w < 0 || w >= m->node_count || !m->node_mask[w]) return false;",
             "m->type_ok[t] = cypher_visibility_edge_type(m->vis, t) ? 1 : 2;",
             "if (t < 0) return false;"):
    if need not in sl:
        bad.append(f"gs_masks_slot: does not hold {need}")
# every type's verdict, or one type's, asked of the object, never assumed
for fn, need in (("gs_masks_resolve_types",
                  "m->type_ok[t] = cypher_visibility_edge_type(m->vis, (int16) t) ? 1 : 2;"),
                 ("gs_masks_resolve_type",
                  "m->type_ok[t] = cypher_visibility_edge_type(m->vis, t) ? 1 : 2;")):
    if need not in re.sub(r"\s+", " ", body_of(src, fn) or ""):
        bad.append(f"{fn}: does not hold {need}")
# PageRank's iterations judge a slot by its type's verdict, asked first
pg = re.sub(r"\s+", " ", body_of(src, "gs_pagerank_gds") or "")
for need in ("if (masked) gs_masks_resolve_types(m);",
             "if (masked && m->type_ok != NULL && (gs.neighbor_types[j] < 0 || m->type_ok[gs.neighbor_types[j]] != 1)) continue;"):
    if need not in pg:
        bad.append(f"gs_pagerank_gds: does not hold {need}")
mc = re.sub(r"\s+", " ", body_of(src, "gs_masks_check") or "")
for need in ("if (m == GS_MASKS_NONE) { gs_refuse_under_row_security(); return true; }",
             "gs.loaded_build_time == m->built"):
    if need not in mc:
        bad.append(f"gs_masks_check: does not hold {need}")
for k in MASKED_KERNELS:
    if "if (!gs_masks_check(m, g))" not in re.sub(r"\s+", " ", body_of(src, k) or ""):
        bad.append(f"{k}: takes masks without checking them first (gs_masks_check)")
for f in glob.glob("src/**/*.c", recursive=True):
    t = open(f, errors="replace").read()
    for own in owners(t, "gs_masks_check"):
        if f != sys.argv[1] or own not in MASKED_KERNELS | {"graph_store_pagerank_filtered", "gs_masks_require",
                                                            "graph_store_masked_type_count"}:
            bad.append(f"{f}: {own} checks masks: list it in MASKED_KERNELS")
for gname, gcall in (("algo_under_row_security", "cypher_visibility_with_call(cxt, algo_masked_run, &call);"),
                     ("algo_view_under_row_security", "if (!cypher_visibility_with_call(cxt, algo_masked_run, &call))")):
    gb = re.sub(r"\s+", " ", body_of(ga, gname) or "")
    for need in ("pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) != ACLCHECK_OK)",
                 "graph_store_answers_snapshot()", "!plexaridb_store_row_filter || !pdb_row_security_restricts()",
                 gcall):
        if need not in gb:
            bad.append(f"{GA}: {gname} does not hold {need}")
gate = re.sub(r"\s+", " ", body_of(ga, "algo_under_row_security") or "")
for need in ("pg_class_aclcheck(relid, GetUserId(), ACL_SELECT) != ACLCHECK_OK) return false;",
             "graph_store_answers_snapshot()", "if (!plexaridb_store_row_filter || !pdb_row_security_restricts()) return false;",
             "cypher_visibility_with_call(cxt, algo_masked_run, &call);"):
    if need not in gate:
        bad.append(f"{GA}: algo_under_row_security does not hold {need}")
if "if (!cypher_visibility_store_base_alone(vis)) return false; m = gs_visibility_masks(vis);" \
        not in re.sub(r"\s+", " ", body_of(ga, "algo_masked_run") or ""):
    bad.append(f"{GA}: algo_masked_run builds masks without asking that the base alone answers "
               "(the masks are over the base's slots)")
for fn, rels in ALGORITHM_CALLS.items():
    af = ALGORITHM_FILES.get(fn, GA)
    b = re.sub(r"\s+", " ", body_of(open(af).read(), fn) or "")
    listed = re.search(r"static const char \*const reads\[\] = \{([^}]*)\};", b)
    names = set(re.findall(r'"(\w+)"', listed.group(1))) if listed else set()
    if names != rels:
        bad.append(f"{af}: {fn} checks SELECT on {sorted(names)}, its SQL form reads {sorted(rels)}")
    runner = ALGORITHM_RUNNERS.get(fn, "")
    if runner == "view_masked_run":
        if not re.search(r"algo_view_under_row_security\(\"\w+\", reads, lengthof\(reads\)\)", b):
            bad.append(f"{af}: {fn} does not take its masked view through algo_view_under_row_security with its reads")
    elif not re.search(r"algo_under_row_security\(\"\w+\", reads, lengthof\(reads\), " + runner + ",", b):
        bad.append(f"{af}: {fn} does not run {runner} through algo_under_row_security with its reads")
for f in glob.glob("src/**/*.c", recursive=True):
    t = open(f, errors="replace").read()
    for own in owners(t, "graphview_for_caller"):
        if (f, own) not in VIEW_BUILDERS:
            bad.append(f"{f}: {own} builds a masked view: only a listed runner, under the gate, may")
    for call in MASKED_VIEW_READS:
        for own in owners(t, call):
            # a runner may list the admitted ids it computed over
            if call == "graph_store_masked_all_nodes" and own in set(ALGORITHM_RUNNERS.values()):
                continue
            if f not in (GV, sys.argv[1]):
                bad.append(f"{f}: {own} calls {call}: only the masked view reads the masks")
gvb = re.sub(r"\s+", " ", body_of(open(GV).read(), "graphview_for_caller") or "")
if not gvb.startswith("{ GraphView *gv; graph_store_masks_prepare(m);"):
    bad.append(f"{GV}: graphview_for_caller builds a view without preparing the masks first")
# Every function that takes a masked view names, in its own reads[], every
# graph relation its file's SQL reads and the two the shared SQL readers
# read (pdb_nodes, pdb_edges): the gate checks SELECT on each, so a caller
# the SQL form would refuse is refused the store too.
GRAPH_RELS = ("pdb_nodes", "pdb_edges", "pdb_edges_undirected", "pdb_edges_topology", "pdb_edge_payload")
for f in glob.glob("src/**/*.c", recursive=True):
    t = open(f, errors="replace").read()
    owners_v = owners(t, "algo_view_under_row_security")
    if not owners_v:
        continue
    named = {"pdb_nodes", "pdb_edges"} | {r for r in GRAPH_RELS if re.search(r"\b(?:FROM|JOIN)\s+" + r + r"\b", t)}
    for own in set(owners_v) - set(ALGORITHM_CALLS):   # those are checked against their own list
        b = re.sub(r"\s+", " ", body_of(t, own) or "")
        listed = re.search(r"static const char \*const reads\[\] = \{([^}]*)\};", b)
        names = set(re.findall(r'"(\w+)"', listed.group(1))) if listed else set()
        if not listed:
            bad.append(f"{f}: {own} takes a masked view without its reads[]")
        elif not named <= names:
            bad.append(f"{f}: {own} checks SELECT on {sorted(names)}, its file's SQL reads {sorted(named)}")
        if not re.search(r"algo_view_under_row_security\(\"\w+\", reads, lengthof\(reads\)\)", b):
            bad.append(f"{f}: {own} takes a masked view without its own reads")
for k in PARALLEL_KERNELS:
    kb = re.sub(r"\s+", " ", body_of(src, k) or "")
    # every type, or the one type a kernel reads (gs_masks_resolve_type)
    rv = re.search(r"gs_masks_resolve_types?\(m[,)]", kb)
    if rv is None or rv.start() > kb.find("#pragma omp"):
        bad.append(f"{k}: a parallel kernel must ask every type verdict before its workers start "
                   "(gs_masks_resolve_types): a verdict runs the executor")

if bad:
    print("check-store-row-security: the store's SQL surface serves a role it must not:")
    print("\n".join("  " + b for b in bad))
    print("A reader calls gs_refuse_under_row_security() at its entry, or is listed")
    print("with its reason in scripts/check-store-row-security.sh; a write or")
    print("maintenance entry point is revoked from PUBLIC in the extension's SQL.")
    sys.exit(1)
print(f"check-store-row-security: {len(names)} SQL-callable store functions and "
      f"{len(tk_names)} node-key functions; every reader by id refuses under row security, "
      "the planner's readers take the token, every writer is revoked from PUBLIC")
PY
