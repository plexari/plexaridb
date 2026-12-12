#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-narrows.sh -- the store's ids narrow a statement's SQL outside a
# single-graph catalog only where that SQL decides the graph itself.
#
# THE CLASS
#
# A scan with an equality on a declared key asks the store which nodes hold
# the value and appends them to its SQL as a list of ids.  The store applies
# no graph scope, no statement scope and no row security.  A reader that
# trusted its answer where any of those hides a row would return the row;
# a reader that never asks where a named graph exists reads every node of
# the label for each lookup, which a statement of many rows pays once a row.
#
# THE RULE
#
# 1. pdb_ctx_store_narrows (cypher_exec_helpers.h) is exactly the function
#    written below: yes in a single-graph catalog; otherwise yes only for
#    the default graph, with no statement scope and no row security
#    restricting the session.  The body is compared whole, so an inverted
#    or dropped condition fails as an added one does; a deliberate change
#    is made here too.
# 2. The test is used in four functions: the node scan and the
#    expansion's source scan (each for the value pairs and for the nodes
#    holding an `id` property), a shortest path's target and a node
#    MERGE's match.  Each is a function that
#    renders the scope clause before the ids are appended
#    (cypher_scope_clause; the MERGE's go to its kept plan, rule 4).  A new use is added to the
#    list below after checking that its SQL keeps its scope clause and its
#    predicate.
# 3. Every other call that asks the store's pairs for ids unconditionally
#    (scan_pairs_resolve_append, or scan_pairs_resolve_ids and
#    scan_pairs_resolve_append_ex with a literal true) comes after a
#    pdb_ctx_default_graph test in its function: those run the ids through
#    SQL with no scope clause, or through a kept plan.
# 4. A node MERGE hands the pairs' nodes to its kept plan under that test,
#    and the kept plan's text is merge_match_text's, scope clause included;
#    the direct read, which tests no membership, keeps its own single-graph
#    condition.
# 6. Every call that asks the store for the nodes holding an `id` property
#    (pdb_hot_id_probe_resolve) comes after one of the two tests in its
#    function: the store's reader returns the default graph's nodes, and in
#    a named graph answers "none" for a node that is only there.
# 7. Inside a named graph the store is asked for the nodes of every graph
#    (the readers' any_graph argument), under pdb_ctx_store_narrows_named,
#    which is exactly the function written below: a named graph that is not
#    external, a default graph that is not either, no statement scope, no
#    row security restricting the session.
#    It is used in the node scan, the expansion's source scan, a shortest
#    path's target and the node MERGE, whose SQL tests the graph's
#    membership rows; outside the MERGE, whose ids go to its kept plan, each
#    such read comes after its function renders the scope clause.  any_graph is an argument and nothing else: the only
#    values written for it are false, the test's result in those functions,
#    a literal true directly under the test, and the parameter itself on
#    the way down to the
#    store's reader.  A reader that takes the ids as its answer never
#    passes it, or it would answer with another graph's nodes.
# 8. A uniqueness constraint's keys are the default graph's, so they are
#    not asked with any_graph (scan_pairs_ids), and the default graph's
#    source key is not either.
# 5. scan_pairs_resolve_append_ex asks the store only with
#    plexaridb.scan_key_pairs on, so the differential can turn it off.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 -I - "$ROOT" <<'PY'
import os, re, sys

root = sys.argv[1]
Q = "src/query/cypher/"
fails = []


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8") as f:
        return f.read()


def strip_comments(text):
    return re.sub(r"/\*.*?\*/", "", text, flags=re.S)


def body(text, name, rel):
    """The braces of the function `name`, from its definition line."""
    m = re.search(r"^" + re.escape(name) + r"\([^)]*\)\s*\{", text, re.M)
    if m is None:
        fails.append(f"{rel}: no definition of {name}")
        return ""
    depth, i = 1, m.end()
    while depth and i < len(text):
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        i += 1
    return text[m.end():i - 1]


def enclosing(text, pos):
    """(name, text of the function from its definition line up to pos)."""
    last = None
    for m in re.finditer(r"^([a-z_0-9]+)\(", text, re.M):
        if m.start() > pos:
            break
        last = m
    return (last.group(1), text[last.start():pos]) if last else ("", "")


WANT = """
    if (pdb_ctx_default_graph(ctx))
        return true;
    if (cypher_exec_scope_active(ctx) || pdb_ctx_graph(ctx) != 1)
        return false;
    return !pdb_row_security_restricts();
"""
helpers_h = read(Q + "cypher_exec_helpers.h")
got = body(helpers_h, "pdb_ctx_store_narrows", Q + "cypher_exec_helpers.h")
if " ".join(strip_comments(got).split()) != " ".join(WANT.split()):
    fails.append("pdb_ctx_store_narrows is not the function this rule holds: it must answer "
                 "yes outside a single-graph catalog only for the default graph, with no "
                 "statement scope and no row security")

WANT_NAMED = """
    if (pdb_ctx_graph(ctx) == 1 || cypher_exec_scope_active(ctx) ||
        pdb_external_graph(pdb_ctx_graph(ctx)) || pdb_external_graph(1))
        return false;
    return !pdb_row_security_restricts();
"""
got = body(helpers_h, "pdb_ctx_store_narrows_named", Q + "cypher_exec_helpers.h")
if " ".join(strip_comments(got).split()) != " ".join(WANT_NAMED.split()):
    fails.append("pdb_ctx_store_narrows_named is not the function this rule holds: yes only "
                 "for a named graph that is not external, with no statement scope and no "
                 "row security")

# The named test's uses, by file and function.
NAMED_SITES = {
    (Q + "cypher_exec.c", "exec_scan_nodes"): 3,
    (Q + "cypher_exec_traverse.c", "try_scan_expand_fusion"): 3,
    (Q + "cypher_exec_mutate.c", "exec_merge_node"): 1,
    (Q + "cypher_exec_traverse.c", "shortest_resolve_targets"): 1,
}
named_seen = {}


def call_args(text, start):
    """The arguments of the call whose opening parenthesis is at start."""
    depth, i, args, cur = 1, start + 1, [], ""
    while depth and i < len(text):
        ch = text[i]
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
            if depth == 0:
                break
        if ch == "," and depth == 1:
            args.append(cur.strip())
            cur = ""
        else:
            cur += ch
        i += 1
    args.append(cur.strip())
    return args


# Where each function takes any_graph, counted from zero.
ANY_GRAPH_AT = {
    "graph_store_pairs_resolve": 5,
    "gs_column_scan_resolve": 5,
    "gs_pairs_use_base": 5,
    "gs_pairs_use_base_view": 4,
    "pdb_hot_id_probe_resolve_ex": 2,
    "scan_pairs_ids": 7,
    "scan_pairs_try": 10,
    "scan_pairs_where_walk": 6,
    "scan_pairs_map_ids": 4,
    "scan_pairs_resolve_ids": 3,
    "scan_pairs_resolve_append_ex": 8,
}
# The functions that hand their own any_graph parameter down.
PASSES_DOWN = {"graph_store_pairs_resolve", "gs_column_scan_resolve",
               "pdb_hot_id_probe_resolve_ex", "scan_pairs_ids", "scan_pairs_try",
               "scan_pairs_where_walk", "scan_pairs_map_ids", "scan_pairs_resolve_ids",
               "scan_pairs_resolve_append_ex"}
def sources():
    """Every C file of the engine and of the enterprise extension, which
    links against the same headers."""
    for top in ("src", "enterprise"):
        for dirpath, _, names in os.walk(os.path.join(root, top)):
            for n in names:
                if n.endswith((".c", ".h")):
                    yield os.path.relpath(os.path.join(dirpath, n), root)


# The two helpers a site hands the test's result to.
TAKES_NAMED = {"scan_pairs_resolve_ids", "scan_pairs_resolve_append_ex"}
for rel in sources():
    if rel:
        text = strip_comments(read(rel))
        if re.search(r"\bany_graph\s*(?:=[^=]|\|=|&=)", text):
            fails.append(f"{rel}: any_graph is assigned: it is an argument handed down, "
                         "and is assigned something other than the test's result nowhere")
        for (srel, sfn) in NAMED_SITES:
            if srel != rel:
                continue
            fbody = strip_comments(body(read(rel), sfn, rel))
            sets = re.findall(r"\bnamed\s*(?:=[^=]|\|=|&=)[^;]*;", fbody)
            if any(not re.fullmatch(r"named = (?:false|pdb_ctx_store_narrows_named\(ctx\));",
                                    " ".join(x.split())) for x in sets):
                fails.append(f"{rel}: {sfn} holds the named test in a variable that is "
                             "assigned something other than the test's result")
        for m in re.finditer(r"\bpdb_ctx_store_narrows_named\s*\(", text):
            fn, _ = enclosing(text, m.start())
            if rel == Q + "cypher_exec_helpers.h" and fn == "pdb_ctx_store_narrows_named":
                continue
            named_seen[(rel, fn)] = named_seen.get((rel, fn), 0) + 1
            if (rel, fn) not in NAMED_SITES:
                fails.append(f"{rel}: {fn} uses pdb_ctx_store_narrows_named and is not a "
                             "listed site: its SQL must test the named graph's membership "
                             "and keep its predicate")
        for name, at in ANY_GRAPH_AT.items():
            for m in re.finditer(r"\b" + name + r"\s*\(", text):
                fn, before = enclosing(text, m.start())
                args = call_args(text, m.end() - 1)
                if len(args) <= at or re.match(r"(const |bool |int64 |StringInfo |GsPairsIds )",
                                               args[0]):
                    continue        # a declaration or the definition
                arg = args[at]
                if arg == "false":
                    continue
                if arg == "any_graph" and fn in PASSES_DOWN:
                    continue
                if arg == "named" and name in TAKES_NAMED and (rel, fn) in NAMED_SITES and \
                        re.search(r"\bnamed = pdb_ctx_store_narrows_named\(ctx\);", before):
                    continue
                if arg == "true" and name == "pdb_hot_id_probe_resolve_ex" and \
                        (rel, fn) in NAMED_SITES and \
                        (re.search(r"if \(probe_label != NULL && "
                                   r"pdb_ctx_store_narrows_named\(ctx\)\)\s*\{?\s*"
                                   r"(?:map|src)_resolved = $", before) or
                         re.search(r"if \(tlabel != NULL && "
                                   r"pdb_ctx_store_narrows_named\(ctx\) &&\s+"
                                   r"inline_map_id_value\(props, &probe_id\)\)\s*"
                                   r"resolved = $", before)):
                    continue
                fails.append(f"{rel}: {fn} passes {arg!r} as {name}'s any_graph: only the "
                             "result of pdb_ctx_store_narrows_named at a listed site asks "
                             "for the nodes of every graph")
# At a named site whose SQL renders its scope clause, every read that asks for
# the nodes of every graph comes after that clause in its function.
for (rel, fn) in NAMED_SITES:
    if (rel, fn) == (Q + "cypher_exec_mutate.c", "exec_merge_node"):
        continue            # the MERGE's ids go to its kept plan (rule 4)
    text = strip_comments(read(rel))
    for m in re.finditer(r"\b(?:pdb_hot_id_probe_resolve_ex|scan_pairs_resolve_append_ex)\s*\(",
                         text):
        efn, before = enclosing(text, m.start())
        if efn == fn and "cypher_scope_clause(" not in before:
            fails.append(f"{rel}: {fn} asks the store for every graph's nodes before it "
                         "renders the scope (cypher_scope_clause)")
for key, uses in NAMED_SITES.items():
    if named_seen.get(key, 0) != uses:
        fails.append(f"{key[0]}: {key[1]} should use pdb_ctx_store_narrows_named {uses} "
                     f"time(s) (found {named_seen.get(key, 0)})")
ids_fn = " ".join(strip_comments(body(read(Q + "cypher_exec_helpers.c"), "scan_pairs_ids",
                                      Q + "cypher_exec_helpers.c")).split())
for want in ("bool external = !any_graph && pdb_external_graph(1);",
             "if (!use_keys || any_graph || !pdb_graph_constraints_key_nodes(1,"):
    if want not in ids_fn:
        fails.append("scan_pairs_ids may ask the default graph's constraint keys or source "
                     f"key with any_graph: it no longer holds `{want}`")
store = strip_comments(read("src/engine/csr/graph_store.c"))
if store.count("if (indef || any_graph)") != 2 or re.search(r"\bany_graph\s*=[^=]", store):
    fails.append("src/engine/csr/graph_store.c: the pairs' reader skips the default-graph "
                 "test other than by its any_graph argument, in its two places")

# The four uses, each by file and function, and what renders the scope there.
SITES = {
    (Q + "cypher_exec.c", "exec_scan_nodes"): ("cypher_scope_clause(", 2),
    (Q + "cypher_exec_traverse.c", "try_scan_expand_fusion"): ("cypher_scope_clause(", 2),
    (Q + "cypher_exec_traverse.c", "shortest_resolve_targets"): ("cypher_scope_clause(", 1),
    # The MERGE's ids go to its kept plan, whose text rule 4 holds.
    (Q + "cypher_exec_mutate.c", "exec_merge_node"): (None, 1),
}
seen = {}
for dirpath, _, names in os.walk(os.path.join(root, "src")):
    for n in names:
        if not n.endswith((".c", ".h")):
            continue
        rel = os.path.relpath(os.path.join(dirpath, n), root)
        text = strip_comments(read(rel))
        for m in re.finditer(r"\bpdb_ctx_store_narrows\s*\(", text):
            fn, before = enclosing(text, m.start())
            if rel == Q + "cypher_exec_helpers.h" and fn == "pdb_ctx_store_narrows":
                continue
            seen[(rel, fn)] = seen.get((rel, fn), 0) + 1
            want = SITES.get((rel, fn))
            if want is None:
                fails.append(f"{rel}: {fn} uses pdb_ctx_store_narrows and is not a listed "
                             "site: its SQL must keep its scope clause and its predicate")
            elif want[0] is not None:
                # The ids are appended where the test, or the variable a
                # MERGE keeps it in, is handed to the helper.
                call = re.search(r"scan_pairs_resolve_append_ex\([^;]*"
                                 r"(?:pdb_ctx_store_narrows\(ctx\)|\bnarrows\b)[^;]*\);",
                                 text[m.start() - 400:])
                at = m.start() - 400 + call.start() if call else m.start()
                if want[0] not in enclosing(text, at)[1]:
                    fails.append(f"{rel}: {fn} appends the store's ids before it renders "
                                 f"the scope ({want[0].rstrip('(')})")
for (rel, fn), (_, uses) in SITES.items():
    if seen.get((rel, fn), 0) != uses:
        fails.append(f"{rel}: {fn} should use pdb_ctx_store_narrows {uses} time(s) "
                     f"(found {seen.get((rel, fn), 0)})")

direct = re.compile(r"scan_pairs_resolve_append_ex\([^;]*pdb_ctx_store_narrows\(ctx\)[^;]*\);")
for rel in (Q + "cypher_exec.c", Q + "cypher_exec_traverse.c"):
    if not direct.search(read(rel)):
        fails.append(f"{rel}: pdb_ctx_store_narrows is not the store test of "
                     "scan_pairs_resolve_append_ex")

mutate = strip_comments(read(Q + "cypher_exec_mutate.c"))
if "narrows = pdb_ctx_store_narrows(ctx);" not in mutate or \
        not re.search(r"if \(pinned && !asked\)\s*\(void\) scan_pairs_resolve_append_ex\([^;]*\bfalse, true, false\);", mutate):
    fails.append("a node MERGE does not pass pdb_ctx_store_narrows to "
                 "scan_pairs_resolve_append_ex")
if "asked = pinned && (narrows || named);" not in mutate or \
        "scan_pairs_resolve_ids(plabel, props_datum, true, named, &pair_ids, &npair)" not in mutate:
    fails.append("a node MERGE hands the pairs' nodes to its kept plan without "
                 "pdb_ctx_store_narrows")
kept = body(read(Q + "cypher_exec_mutate.c"), "merge_match_kept", Q + "cypher_exec_mutate.c")
if "merge_match_text(sql, mn, label, props, ctx, vals + 1, &nvals);" not in kept:
    fails.append("a node MERGE's kept plan is not merge_match_text's text, which "
                 "carries the scope clause")
# The guard of each widened call, whole: an inverted or widened condition, or
# the test moved to a statement that guards nothing, is not this text.
GUARDS = {
    Q + "cypher_exec.c":
        "if (pdb_ctx_store_narrows(ctx)) map_resolved = pdb_hot_id_probe_resolve(",
    Q + "cypher_exec_traverse.c":
        "if (probe_label != NULL && pdb_ctx_store_narrows(ctx)) "
        "src_resolved = pdb_hot_id_probe_resolve(",
    Q + "cypher_exec_traverse.c#shortest":
        "if (tlabel != NULL && pdb_ctx_store_narrows(ctx) && "
        "inline_map_id_value(props, &probe_id)) resolved = pdb_hot_id_probe_resolve(",
    Q + "cypher_exec_mutate.c":
        "if (!plexaridb_merge_match_native || !pdb_ctx_default_graph(ctx) || "
        "pdb_session_restricted() || pdb_tenant_active() || pdb_external_graph(1) || "
        "XactReadOnly || IsInParallelMode()) return false;",
}
for key, guard in GUARDS.items():
    rel = key.split("#")[0]
    if " ".join(strip_comments(read(rel)).split()).count(guard) != 1:
        fails.append(f"{rel}: the guard of a store lookup is not the one this rule holds: "
                     f"{guard}")
# The nodes holding an `id` property are asked of the store under either test.
for rel in sorted(os.listdir(os.path.join(root, Q))):
    if not rel.endswith(".c"):
        continue
    text = strip_comments(read(Q + rel))
    for m in re.finditer(r"\bpdb_hot_id_probe_resolve(?:_ex)?\s*\(", text):
        fn, before = enclosing(text, m.start())
        if fn in ("pdb_hot_id_probe_resolve", "pdb_hot_id_probe_resolve_ex"):
            continue
        if "pdb_ctx_default_graph(ctx)" not in before and \
                "pdb_ctx_store_narrows(ctx)" not in before and \
                "pdb_ctx_store_narrows_named(ctx)" not in before:
            fails.append(f"{Q}{rel}: {fn} asks the store for an id's nodes with no "
                         "graph test before it")

# Callers that ask the store unconditionally.
uncond = re.compile(
    r"\bscan_pairs_resolve_append\s*\("
    r"|\bscan_pairs_resolve_ids\s*\([^;]*?,\s*true\s*,"
    r"|\bscan_pairs_resolve_append_ex\s*\([^;]*?,\s*true\s*,\s*(?:true|false)\s*,\s*\w+\s*\)")
for rel in sorted(os.listdir(os.path.join(root, Q))):
    if not rel.endswith(".c"):
        continue
    text = strip_comments(read(Q + rel))
    for m in uncond.finditer(text):
        fn, before = enclosing(text, m.start())
        if fn in ("scan_pairs_resolve_append", "scan_pairs_resolve_append_ex",
                  "scan_pairs_resolve_ids"):
            continue        # the helpers' own definitions
        if "pdb_ctx_default_graph(ctx)" not in before and \
                "asked = pinned && (narrows || named);" not in before:
            fails.append(f"{Q}{rel}: {fn} asks the store's pairs unconditionally with no "
                         "pdb_ctx_default_graph test before it")

helpers_c = read(Q + "cypher_exec_helpers.c")
for fn in ("scan_pairs_resolve_append_ex", "scan_pairs_resolve_ids"):
    if "store_ok = store_ok && plexaridb_scan_key_pairs;" not in \
            body(helpers_c, fn, Q + "cypher_exec_helpers.c"):
        fails.append(f"{fn} does not honour plexaridb.scan_key_pairs")

if fails:
    print("check-store-narrows: the store's ids may narrow SQL only under these conditions:")
    for f in fails:
        print("  " + f)
    sys.exit(1)
print("check-store-narrows: OK (each use after its function renders the scope; the "
      "test is the function this rule holds; unconditional callers sit behind the "
      "single-graph test)")
PY
