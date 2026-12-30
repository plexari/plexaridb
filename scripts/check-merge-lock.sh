#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-merge-lock.sh -- every MERGE takes its pattern's lock through the one
# lock function, and checks its snapshot before it creates.
#
# THE CLASS
#
# MERGE is the extension's only uniqueness tool, and a row lock covers only
# rows that exist, so two MERGEs of one pattern must serialize on a lock
# keyed by the pattern.  A MERGE path that makes its own key gets it wrong
# in the ways this rule prevents: a hashtext() key in the user's own
# pg_advisory space, with no graph in the key (so graphs wait on each
# other), the labels in written order, and 1 and 1.0 apart.  A path that
# takes no lock at all creates duplicates.  And under REPEATABLE READ or
# SERIALIZABLE, a path that does not check its snapshot after the lock
# creates a duplicate of a pattern committed after its snapshot.
#
# THE RULE
#
# 1. Nothing under src/ or sql/ calls pg_advisory_*: every lock the
#    extension takes is in its own advisory fields (plexaridb.h).  A lock
#    in the user's pg_advisory space collides with the user's own locks: a
#    session holding the same key would stall every writer that needs it.
# 1b. Nor does any C code build a tag in PostgreSQL's own fields 1 and 2
#    (SET_LOCKTAG_ADVISORY with field 1 or 2, SET_LOCKTAG_INT64), which is
#    what pg_advisory_* takes: the call is banned above, the tag would get
#    past it.  Two exemptions, named, both testing only: the store pause
#    (gs_debug_pause_at in graph_store.c) and the group hold
#    (gs_debug_group_hold, same file) each wait for a lock in field 1 that
#    the test holds from SQL, and run only in a session where a superuser
#    set plexaridb.debug_store_pause or plexaridb.debug_claim_path.
# 2. The private advisory fields (plexaridb.h) are distinct, defined there
#    only, and each is set by its own file: PDB_MERGE_LOCK_FIELD by
#    cypher_merge_lock.c, PDB_EDGE_TYPE_LOCK_FIELD by edge_type_lock.c,
#    PDB_COUNT_FOLD_LOCK_FIELD by label_counts.c.
# 2b. Tenants lock apart only as the engine keeps them apart: both Cypher
#    pattern builders name the statement's tenant (ctx->scope_tenant_id),
#    the SQL entry points the session's, and cypher_merge_creating refuses
#    when plexaridb.tenant_id changed since; PDB_MERGE_TENANT_LOCK_FIELD is
#    cypher_merge_lock.c's, and the creator entries carry the tenant.
# 2c. A statement of many patterns takes its graph's gate before its
#    first stripe (cypher_merge_lock_all; exec_merge_path takes every
#    row's locks through it before its first row), so two transactions of several such statements take turns
#    where they would deadlock; under a tenant the graph's gate is taken
#    in share mode, so no tenant holds up another's.
# 3. Cypher's MERGE (exec_merge_path, a path MERGE, too: every lock
#    before its match, cypher_merge_creating before its create):
#    merge_relationship_row and exec_merge_node each call
#    cypher_merge_lock() before their match query, and
#    cypher_merge_creating() before their insert; exec_merge_node takes
#    every row's lock first through merge_lock_rows, which calls
#    cypher_merge_lock_all().
# 4. apoc.merge.node and apoc.merge.relationship
#    (sql/extension/023_apoc_create_merge_procs.sql) call
#    pdb_merge_lock_node / pdb_merge_lock_relationship before their match,
#    with creating => true before their insert, and match through the
#    statement graph's members (apoc__graph_nodes / apoc__graph_edges) and
#    insert through the helpers that write it -- the graph the lock takes
#    (cypher_statement_graph_id), never a literal graph.
#
# KNOWN LIMITS: the order checks compare text offsets within one function;
# a MERGE path added under another name is not found -- add it here.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys

bad = []


def strip_c(src, strings=True):
    """Blank comments, and string contents unless strings=False, keeping
    offsets."""
    out = list(src)
    i, n = 0, len(src)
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
            if strings:
                for k in range(i + 1, min(j, n)):
                    if out[k] != "\n":
                        out[k] = " "
            i = j + 1
        else:
            i += 1
    return "".join(out)


def c_function(code, name, text=None):
    """The body of a function, found in code (comments and strings
    blanked), returned from text (the same offsets) when given."""
    m = re.search(r"^%s\s*\(" % re.escape(name), code, re.M)
    if not m:
        return None
    brace = code.find("{", m.end())
    i, depth = brace + 1, 1
    while i < len(code) and depth:
        depth += {"{": 1, "}": -1}.get(code[i], 0)
        i += 1
    return (text if text is not None else code)[brace:i]


# 1. No user-space advisory lock under src/ or sql/: in C a call or a
#    literal in SQL text, in SQL any use outside a comment.
CALL = re.compile(r"pg_advisory\w*\s*\(")
TAG = re.compile(r"SET_LOCKTAG_INT64\s*\(|SET_LOCKTAG_ADVISORY\s*\(")
TAG_EXEMPT = ("src/engine/csr/graph_store.c", ("gs_debug_pause_at", "gs_debug_group_hold"))
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    raw = open(path).read()
    # Comments blanked, strings kept: a call is code or SQL text.
    text = strip_c(raw, strings=False)
    for m in CALL.finditer(text):
        bad.append(f"{path}:{raw.count(chr(10), 0, m.start()) + 1}: {m.group(0).rstrip('(')} -- "
                   "the extension's locks are its own (plexaridb.h), never the user's space")
    code = strip_c(raw)
    exempt = [b for b in (c_function(code, f) for f in TAG_EXEMPT[1]) if b is not None] \
        if path == TAG_EXEMPT[0] else []
    for m in TAG.finditer(code):
        depth, i = 1, m.end()
        while i < len(code) and depth:
            depth += {"(": 1, ")": -1}.get(code[i], 0)
            i += 1
        args = code[m.end():i - 1]
        user = m.group(0).startswith("SET_LOCKTAG_INT64") or \
            re.search(r",\s*[12]\s*$", args) is not None
        if not user:
            continue
        if any(code[m.start():i] in b for b in exempt):
            continue
        bad.append(f"{path}:{raw.count(chr(10), 0, m.start()) + 1}: an advisory tag in "
                   "PostgreSQL's field 1 or 2 -- the extension's locks are its own "
                   "(plexaridb.h), never the user's space")
for path in sorted(glob.glob("sql/**/*.sql", recursive=True)):
    for n, line in enumerate(open(path), 1):
        if CALL.search(line.split("--", 1)[0]):
            bad.append(f"{path}:{n}: {CALL.search(line).group(0).rstrip('(')} -- the extension's "
                       "locks are its own (plexaridb.h), never the user's space")

# 2. The private fields.
hdr = open("src/include/plexaridb.h").read()
fields = dict(re.findall(r"#define\s+(PDB_\w+_LOCK_FIELD)\s+(\d+)", hdr))
for need in ("PDB_EDGE_LOCK_FIELD", "PDB_NODE_LOCK_FIELD", "PDB_MERGE_LOCK_FIELD",
             "PDB_EDGE_TYPE_LOCK_FIELD", "PDB_COUNT_FOLD_LOCK_FIELD",
             "PDB_MERGE_TENANT_LOCK_FIELD", "PDB_EDGE_TYPE_ID_LOCK_FIELD",
             "PDB_EDGE_TYPE_NAME_LOCK_FIELD",
             "PDB_MERGE_GATE_LOCK_FIELD", "PDB_MERGE_TENANT_GATE_LOCK_FIELD"):
    if need not in fields:
        bad.append(f"src/include/plexaridb.h: {need} is not defined there")
vals = list(fields.values())
if len(vals) != len(set(vals)) or set(vals) & {"1", "2"}:
    bad.append(f"src/include/plexaridb.h: the private lock fields {fields} must be distinct "
               "and apart from PostgreSQL's 1 and 2")
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    code = strip_c(open(path).read())
    if re.search(r"#define\s+PDB_\w+_LOCK_FIELD\b", code):
        bad.append(f"{path}: defines a private lock field; they live in plexaridb.h")
    for field, owner in (("PDB_MERGE_LOCK_FIELD", "cypher_merge_lock.c"),
                         ("PDB_MERGE_TENANT_LOCK_FIELD", "cypher_merge_lock.c"),
                         ("PDB_MERGE_GATE_LOCK_FIELD", "cypher_merge_lock.c"),
                         ("PDB_MERGE_TENANT_GATE_LOCK_FIELD", "cypher_merge_lock.c"),
                         ("PDB_EDGE_TYPE_ID_LOCK_FIELD", "edge_type_lock.c"),
                         ("PDB_EDGE_TYPE_LOCK_FIELD", "edge_type_lock.c"),
                         ("PDB_EDGE_TYPE_NAME_LOCK_FIELD", "edge_type_lock.c"),
                         ("PDB_COUNT_FOLD_LOCK_FIELD", "label_counts.c")):
        if field in code and not path.endswith(owner):
            bad.append(f"{path}: uses {field}; only {owner} takes that lock")

# 2c. The gate of a statement of many patterns: taken before any stripe,
# never by a tenant exclusively on the graph, and by the path MERGE before
# its first row.
_ml = strip_c(open("src/query/cypher/cypher_merge_lock.c").read())
_all = re.search(r"\ncypher_merge_lock_all\([^)]*\)\s*\{(.*?)\n\}", _ml, re.S)
if not _all or "merge_gate(" not in _all.group(1) or \
        _all.group(1).index("merge_gate(") > _all.group(1).index("merge_lock_shared_stripe("):
    bad.append("src/query/cypher/cypher_merge_lock.c: cypher_merge_lock_all must take the gate before its first stripe")
_g = re.search(r"\nmerge_gate\([^)]*\)\s*\{(.*?)\n\}", _ml, re.S)
if not _g or "tenant != 0 ? ShareLock : ExclusiveLock" not in _g.group(1):
    bad.append("src/query/cypher/cypher_merge_lock.c: merge_gate must take the graph's gate in share mode under a tenant")
_mut = strip_c(open("src/query/cypher/cypher_exec_mutate.c").read())
_mp = re.search(r"\nexec_merge_path\([^)]*\)\s*\{(.*?)\n\}", _mut, re.S)
if not _mp or "merge_path_lock_rows(" not in _mp.group(1) or \
        _mp.group(1).index("merge_path_lock_rows(") > _mp.group(1).index("cypher_merge_lock_all("):
    bad.append("src/query/cypher/cypher_exec_mutate.c: exec_merge_path must take every row's locks (merge_path_lock_rows) before its first row")
_pl = re.search(r"\nmerge_path_lock_rows\([^)]*\)\s*\{(.*?)\n\}", _mut, re.S)
if not _pl or "cypher_merge_lock_all(" not in _pl.group(1):
    bad.append("src/query/cypher/cypher_exec_mutate.c: merge_path_lock_rows must take the rows' locks through cypher_merge_lock_all")

# 3. Cypher's MERGE.
MUT = "src/query/cypher/cypher_exec_mutate.c"
mut_raw = open(MUT).read()
mut_code = strip_c(mut_raw)

# 2b. The tenant split.
for fn in ("merge_node_desc", "merge_rel_desc"):
    mm = re.search(r"\n" + fn + r"\([^)]*\)\s*\{(.*?)\n\}", mut_code, re.S)
    if not mm or "d->tenant = ctx->scope_tenant_id" not in mm.group(1):
        bad.append(f"{MUT}: {fn} does not name the statement's tenant (d->tenant = ctx->scope_tenant_id)")
ML = "src/query/cypher/cypher_merge_lock.c"
ml_code = strip_c(open(ML).read())
if ml_code.count("d.tenant = cypher_exec_scope_tenant_now()") != 2:
    bad.append(f"{ML}: the SQL entry points must each name the session's tenant (d.tenant = cypher_exec_scope_tenant_now())")
mm = re.search(r"\ncypher_merge_creating\([^)]*\)\s*\{(.*?)\n\}", ml_code, re.S)
if not mm or not re.search(r"if \(tenant != merge_tenant_hash\(cypher_exec_scope_tenant_now\(\)\) \|\|", mm.group(1)) or "merge_note_pending(MyDatabaseId, d->graph_id, hash, tenant)" not in mm.group(1):
    bad.append(f"{ML}: cypher_merge_creating must refuse a changed plexaridb.tenant_id and record the tenant's creation")
if not re.search(r"uint64\s+tenant;", ml_code.split("MergeCreatorEntry;")[0]):
    bad.append(f"{ML}: the creator entries must carry the tenant")
# Comments blanked, string literals kept: the anchors are SQL text.
mut = strip_c(mut_raw, strings=False)


def order(fn, body, first, then, what):
    a, b = body.find(first), body.find(then)
    if a < 0:
        bad.append(f"{MUT}: {fn} does not call {first.rstrip('(')}")
    elif b < 0:
        bad.append(f"{MUT}: {fn}: {what} not found")
    elif a > b:
        bad.append(f"{MUT}: {fn} calls {first.rstrip('(')} after {what}")


rel = c_function(mut_code, "merge_relationship_row", mut) or ""
node = c_function(mut_code, "exec_merge_node", mut) or ""
rows = c_function(mut_code, "merge_lock_rows", mut) or ""
order("merge_relationship_row", rel, "cypher_merge_lock(", "kept_text_run(", "its match query")
order("merge_relationship_row", rel, "cypher_merge_creating(", "cypher_edge_insert(",
      "its insert")
order("exec_merge_node", node, "cypher_merge_lock(", "ORDER BY pdb_nodes.node_id FOR UPDATE", "its match query")
order("exec_merge_node", node, "cypher_merge_creating(", "cypher_node_insert(", "its insert")
order("exec_merge_node", node, "merge_lock_rows(", "cypher_merge_lock(", "the row's own lock")
# A path MERGE: every row's locks before its match, the snapshot check of
# each before its create, and its descriptors named by the statement's
# tenant.
path = c_function(mut_code, "exec_merge_path", mut) or ""
order("exec_merge_path", path, "cypher_merge_lock_all(", "cypher_exec_plan(mn->path_match",
      "its match")
order("exec_merge_path", path, "cypher_merge_creating(", "cypher_exec_plan(mn->path_create",
      "its create")
# The rows of a path MERGE that wait to be created together: a row waits
# only after its snapshot check, the waiting rows' create is run by
# merge_path_write_waiting alone and only from exec_merge_path, and rows
# wait only outside every scope, tenant, restricted session and row
# security, where each row's create is checked as it is written.
order("exec_merge_path", path, "cypher_merge_creating(", "waits = true", "a row's wait")
# The match and the create run under merge_path_push_snapshot's snapshot,
# which under REPEATABLE READ carries the current command: a row sees what
# the statement's earlier rows created.
_snap = c_function(mut_code, "merge_path_push_snapshot") or ""
if "UpdateActiveSnapshotCommandId()" not in _snap:
    bad.append(f"{MUT}: merge_path_push_snapshot does not carry the current command "
               "under REPEATABLE READ (UpdateActiveSnapshotCommandId)")
for _fn in ("exec_merge_path", "merge_path_write_waiting"):
    _b = c_function(mut_code, _fn) or ""
    if "merge_path_push_snapshot()" not in _b or "PushActiveSnapshot(" in _b:
        bad.append(f"{MUT}: {_fn} does not take its snapshot from merge_path_push_snapshot")
# A row whose key a waiting row has is matched after that row's write.
_hit = re.search(r"if \(merge_path_key_waits\(&waiting, key, false\)\)\s*\{\s*"
                 r"merge_path_write_waiting\(", path_code_early := (c_function(mut_code, "exec_merge_path") or ""))
if not _hit or _hit.start() > path_code_early.find("cypher_exec_plan(mn->path_match"):
    bad.append(f"{MUT}: exec_merge_path does not write the waiting rows before the match "
               "of a row whose key one of them has")
waiting = c_function(mut_code, "merge_path_write_waiting") or ""
path_code = c_function(mut_code, "exec_merge_path") or ""
_create = "cypher_exec_plan(mn->path_create"
if mut_code.count(_create) != path_code.count(_create) + waiting.count(_create) or \
        waiting.count(_create) != 1:
    bad.append(f"{MUT}: a path MERGE's create runs outside exec_merge_path and "
               "merge_path_write_waiting")
# every call, and the definition
if mut_code.count("merge_path_write_waiting(") != path_code.count("merge_path_write_waiting(") + 1:
    bad.append(f"{MUT}: a path MERGE's waiting rows are written outside exec_merge_path")
applies = c_function(mut_code, "merge_path_batch_applies", mut) or ""
for cond in ("cypher_exec_scope_active(ctx)", "pdb_tenant_active()",
             "pdb_session_restricted()", "pdb_row_security_restricts()",
             "mn->on_match_count != 0", "mn->on_create_count != 0",
             "!mn->path_batch_shape"):
    if cond not in applies:
        bad.append(f"{MUT}: merge_path_batch_applies does not ask {cond}")
if "merge_path_batch_applies(mn, ctx, child_rs)" not in path:
    bad.append(f"{MUT}: exec_merge_path does not ask merge_path_batch_applies before a row waits")
pdescs = c_function(mut_code, "merge_path_descs", mut) or ""
if "d->tenant = ctx->scope_tenant_id" not in pdescs:
    bad.append(f"{MUT}: merge_path_descs does not name the statement's tenant "
               "(d->tenant = ctx->scope_tenant_id)")
if "cypher_merge_lock_all(" not in rows:
    bad.append(f"{MUT}: merge_lock_rows does not take the locks through cypher_merge_lock_all()")

# 4. apoc.merge.*
APOC = "sql/extension/023_apoc_create_merge_procs.sql"
sql = open(APOC).read()


def sql_function(name):
    m = re.search(r"CREATE OR REPLACE FUNCTION %s\(.*?\$\$(.*?)\$\$" % re.escape(name), sql, re.S)
    return m.group(1) if m else None


for fn, lockfn, matchsel, insertfn in (
        ("apoc_merge_node", "pdb_merge_lock_node", "FROM apoc__graph_nodes n",
         "apoc__crm_insert_node("),
        ("apoc_merge_relationship", "pdb_merge_lock_relationship", "FROM apoc__graph_edges e",
         "apoc__crm_insert_edge(")):
    body = sql_function(fn)
    if body is None:
        bad.append(f"{APOC}: {fn} not found")
        continue
    lock_at = body.find(lockfn + "(")
    create_at = body.find(lockfn + "(", lock_at + 1)
    match_at = body.find(matchsel)
    insert_at = body.find(insertfn)
    if lock_at < 0 or match_at < 0 or lock_at > match_at:
        bad.append(f"{APOC}: {fn} must call {lockfn}() before its match")
    if create_at < 0 or insert_at < 0 or create_at > insert_at or \
            not re.search(re.escape(lockfn) + r"\([^;]*,\s*true\)", body[create_at:insert_at]):
        bad.append(f"{APOC}: {fn} must call {lockfn}(..., true) before its insert")
    if re.search(r"_in_graph_id\([^)]*,\s*\d+\s*\)", body) or \
            re.search(r"\bFROM\s+pdb_(nodes|edges)\b", body):
        bad.append(f"{APOC}: {fn} matches outside the statement graph's members")
# The insert helpers write the statement's graph, the one the lock takes.
for helper in ("apoc__crm_insert_node", "apoc__crm_insert_edge"):
    hb = sql_function(helper)
    if hb is None or "pdb_statement_graph_id()" not in hb:
        bad.append(f"{APOC}: {helper} must write the statement's graph (pdb_statement_graph_id())")
merge_c = strip_c(open("src/query/cypher/cypher_merge_lock.c").read())
if "cypher_statement_graph_id(" not in merge_c:
    bad.append("src/query/cypher/cypher_merge_lock.c: the SQL wrappers must lock in the "
               "statement's graph (cypher_statement_graph_id)")

if bad:
    print("check-merge-lock: a MERGE path takes its own lock, or none:")
    print("\n".join("  " + b for b in bad))
    print("Lock the pattern through cypher_merge_lock() (C) or pdb_merge_lock_node /")
    print("pdb_merge_lock_relationship (SQL), and call the creating check before the insert.")
    sys.exit(1)
print("check-merge-lock: no pg_advisory lock under src/ or sql/; the Cypher node and "
      "relationship MERGE and apoc.merge.node / relationship take the one pattern lock and "
      "check their snapshot before they create")
PY
