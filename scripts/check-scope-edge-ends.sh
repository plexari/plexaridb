#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-scope-edge-ends.sh -- relationship reads admit a relationship only
# when both its ends are nodes the caller can see.
#
# THE CLASS
#
# Row security on pdb_nodes hides a node; it does not hide the
# relationships that touch it, which live in pdb_edges_topology.  A reader
# that builds its answer from relationships alone -- a degree, a triangle,
# a neighbour list -- then names or counts a node the caller cannot read.
# The graph store admits a relationship only when both its ends pass, and
# pdb_enable_rls installs the same rule as a policy, but a policy on
# pdb_nodes alone states nothing about relationships.  The C scope helpers
# (pdb_scope_clause_membership, pdb_scope_join, pdb_scope_clause_param, in
# src/engine/storage/plexaridb.c) apply the rule: for a relationship alias
# they write a condition, guarded at execution, that asks each end through
# _pdb_scope_end_visible.  A reader that does not go through them, a
# helper that returns before writing the condition, or a second rendering
# that drifts from the first, brings the class back.
#
# THE RULE
#
#   1. The condition is rendered once.  The names _pdb_scope_end_visible
#      and _pdb_scope_ends_unenforced appear in C string literals only in
#      scope_edge_ends_condition, and each of the three helpers calls it
#      for a relationship alias before its first return.  The guard is
#      handed the role the text is written for, GetUserId(): the guard
#      skips the probe only for that role, whose plan carries its policies.
#   2. A C function whose string literals read pdb_edges,
#      pdb_edges_undirected or pdb_edges_topology calls a scope helper
#      (directly, through the Cypher wrappers cypher_scope_* and
#      cypher_session_scope_clause, or through any function that hands a
#      relationship alias to one), or is listed in READERS_EXEMPT with
#      the reason it may read every relationship.  The check is per
#      function: a function with one helper call and two reads passes.
#      SQL and PL/pgSQL bodies are held to the same rule by
#      check-sql-edge-scope.sh, through the SQL scope helpers.
#   3. A relationship alias handed to a helper (PDB_SCOPE_EDGE) is the
#      alias of pdb_edges, pdb_edges_undirected or pdb_edges_topology in the
#      same C function, so from_node and to_node are its ends; an alias
#      that cannot be traced there (a derived relation, an alias held in a
#      variable) is listed in ALIASES_EXEMPT with what it names.
#
#   An exemption that no longer matches a site fails, so the lists cannot
#   outlive their cases.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

# "file:function" -> why it may read every relationship
READERS_EXEMPT = {
    "src/query/cypher/cypher_exec_mutate.c:key_holders":
        "reads, before a SET writes a null, which of the ids the statement is "
        "about to write hold the key, only to count the write; the count takes "
        "an id only once the scoped write has returned it, and nothing read "
        "here reaches a row or an answer",
    "src/engine/csr/graph_store.c:graph_store_build_pg":
        "builds the graph store from every relationship, as the store's owner; "
        "readers of the store apply the both-ends rule themselves",
    "src/engine/storage/mapped_graph_register.c:vgraph_add_relation_internal":
        "registers a topology graph's relation: writes membership rows for "
        "relationships it just created, an administrative step, not a read for a caller",
    "src/engine/storage/graph_constraints.c:pdb_graph_constraints_check_existing":
        "an integrity check over every relationship of a type; a check that saw "
        "a filtered graph could pass when it should fail",
    "src/engine/storage/plexaridb.c:pdb_membership_remove":
        "a write: locks the relationships of a node the caller takes out of a "
        "graph, as its caller under row security, so they leave with it; it "
        "returns how many left, as the functions it serves always did",
    "src/engine/storage/plexaridb.c:pdb_prewarm":
        "counts the relationship table to load its pages into the cache; answers "
        "nothing about a node",
    "src/engine/tam/graph_tam.c:pdb_tam_tuple_insert":
        "the table name appears only in an error message's text",
    "src/query/cypher/cypher_exec_traverse.c:native_fetch_props":
        "fetches the properties of relationships a walk has already admitted, "
        "by their ids",
    "src/query/cypher/cypher_exec_traverse.c:var_expand_audit_steps":
        "writes the FROM of the access-control audit's step query as a derived "
        "relation e; each caller applies the scope helper to e",
    "src/query/cypher/cypher_expr.c:pdb_edge_jsonb_check":
        "a test's yes or no that two JSONB builders agree for one relationship; "
        "refuses under the engine's scope and names no node",
    "src/runtime/guc/plexaridb_guc.c:pdb_register_gucs":
        "the table name appears only in a setting's description",
}

# "file:function:alias" -> what the alias names
_CSR_HOP = ("a hop's relationship rows, read from the CSR by "
            "collapse_csr_edge_relation or from pdb_edges, with from_node and to_node")
_CHAIN_HOP = "a hop's JOIN pdb_edges, its alias formatted with the hop number"
_AUDIT = ("the access-control audit's derived relation over pdb_edges rows "
          "(var_expand_audit_steps), which keeps from_node and to_node")
ALIASES_EXEMPT = {
    "src/engine/algorithms/structure/neighbour_source.c:list_edges:\"e\"":
        "pdb_edges or pdb_edges_topology, chosen by whether a weight is read",
    "src/query/cypher/cypher_exec_agg.c:try_aggregate_tree_pushdown:scope_e": _CHAIN_HOP,
    "src/query/cypher/cypher_exec_traverse.c:append_fused_hop_edge_join:scope_e": _CHAIN_HOP,
    "src/query/cypher/cypher_exec_traverse.c:append_anchored_final_hop_join:scope_e": _CHAIN_HOP,
    "src/query/cypher/cypher_exec_traverse.c:build_split_closure_sql:alias": _CSR_HOP,
    "src/query/cypher/cypher_exec_traverse.c:build_split_closure_sql:\"e1\"": _CSR_HOP,
    "src/query/cypher/cypher_exec_traverse.c:build_split_closure_sql:eN_alias": _CSR_HOP,
    "src/query/cypher/cypher_exec_traverse.c:build_reverse_collapse_sql:alias":
        "pdb_r<hop>, a materialized subset of one hop's relationship rows with "
        "from_node and to_node",
    "src/query/cypher/cypher_exec_traverse.c:build_reverse_collapse_sql:\"e1\"":
        "pdb_r1, a materialized subset of the first hop's relationship rows with "
        "from_node and to_node",
    "src/query/cypher/cypher_exec_traverse.c:try_multihop_collapse:\"e1\"": _CSR_HOP,
    "src/query/cypher/cypher_exec_traverse.c:cypher_acl_audit_pattern:\"e\"": _AUDIT,
    "src/query/cypher/cypher_exec_traverse.c:var_expand_acl_audit:\"e\"": _AUDIT,
    "src/query/cypher/cypher_expr.c:subq_scope_edge:alias":
        "e<n>, a subquery pattern's JOIN pdb_edges, formatted by its caller",
    "src/query/cypher/cypher_func.c:func_apoc_scoped:kind == LABELS ? \"pdb_nodes\" : \"e\"":
        "e is pdb_edges; pdb_nodes goes with PDB_SCOPE_NODE",
}

KEYWORDS = {"WHERE", "ON", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "FULL", "CROSS",
            "NATURAL", "SET", "GROUP", "ORDER", "LIMIT", "OFFSET", "USING", "UNION",
            "EXCEPT", "INTERSECT", "HAVING", "WINDOW", "LATERAL", "RETURNING", "FOR",
            "TABLESAMPLE", "FETCH"}
RELS = ("pdb_edges", "pdb_edges_undirected", "pdb_edges_topology")
HELPERS = ("pdb_scope_clause_membership", "pdb_scope_join", "pdb_scope_clause_param")
READ = re.compile(r"(?<!DELETE )\b(?:FROM|JOIN)\s+(?:plexaridb\.)?(pdb_edges(?:_undirected|_topology)?)\b", re.I)
HELP = re.compile(r"\b(?:pdb_scope_(?:join|clause|clause_membership|clause_param)"
                  r"|cypher_scope_\w+|cypher_session_scope_clause)\s*\(")
EDGE_CALL = re.compile(r"\b(pdb_scope_(?:join|clause|clause_membership|clause_param)"
                       r"|cypher_scope_\w+|cypher_session_scope_clause)\s*\(([^;]*?)"
                       r"\bPDB_SCOPE_EDGE\b", re.S)
FUNC = re.compile(r"^([A-Za-z_]\w*)\s*\([^;{]*?\)\s*\n\{(.*?)^\}", re.S | re.M)
LIT = re.compile(r'"((?:[^"\\]|\\.)*)"')
TOKENS = re.compile(r'"(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)*\'|/\*.*?\*/|//[^\n]*', re.S)


def code_of(body):
    """The body with its comments blanked (lines kept) and its literals kept."""
    return TOKENS.sub(lambda t: t.group(0) if t.group(0)[0] in "\"'"
                      else re.sub(r"[^\n]", " ", t.group(0)), body)

files = [f for f in subprocess.run(["git", "ls-files", "src"], capture_output=True,
                                   text=True, check=True).stdout.split()
         if f.endswith(".c")]
if not files:
    sys.exit("check-scope-edge-ends: found no C files -- have the paths moved?")

# A function that hands a relationship alias to a helper wraps it: a
# reader calling the wrapper goes through the helper.
sources = {}
wrappers = set()
for path in files:
    with open(path, encoding="utf-8", errors="replace") as f:
        sources[path] = f.read()
    for m in FUNC.finditer(sources[path]):
        if EDGE_CALL.search(code_of(m.group(2))):
            wrappers.add(m.group(1))
WRAP = re.compile(r"\b(?:" + "|".join(sorted(wrappers)) + r")\s*\(") if wrappers else None

bad = []
used_readers, used_aliases = set(), set()
renderer = "src/engine/storage/plexaridb.c"
render_seen = False
helpers_seen = set()

for path in files:
    src = sources[path]
    for m in FUNC.finditer(src):
        name, body = m.group(1), code_of(m.group(2))
        line = src.count("\n", 0, m.start()) + 1
        lits = " ".join(LIT.findall(body))

        # 1. one rendering, and every helper writes it before returning
        for guard in ("_pdb_scope_end_visible", "_pdb_scope_ends_unenforced"):
            if guard in lits and not (path == renderer and name == "scope_edge_ends_condition"):
                bad.append(f"{path}:{line}: {name} writes {guard} itself; the condition "
                           "is rendered only by scope_edge_ends_condition")
        if path == renderer and name == "scope_edge_ends_condition":
            render_seen = ("_pdb_scope_end_visible" in lits and "_pdb_scope_ends_unenforced" in lits
                           and re.search(r"GetUserNameFromId\(\s*GetUserId\(\)", body) is not None)
        if path == renderer and name in HELPERS:
            helpers_seen.add(name)
            call = re.search(r"\bscope_edge_ends_condition\s*\(", body)
            ret = re.search(r"\breturn\b", body)
            if call is None or (ret is not None and ret.start() < call.start()):
                bad.append(f"{path}:{line}: {name} does not call scope_edge_ends_condition "
                           "before its first return")
            elif "PDB_SCOPE_EDGE" not in body[:call.start()]:
                bad.append(f"{path}:{line}: {name} calls scope_edge_ends_condition without "
                           "testing for a relationship alias")

        # 2. a relationship reader goes through a helper
        if READ.search(lits) and not HELP.search(body) and not (WRAP and WRAP.search(body)):
            key = f"{path}:{name}"
            if key in READERS_EXEMPT:
                used_readers.add(key)
            else:
                rels = sorted({r.lower() for r in READ.findall(lits)})
                bad.append(f"{path}:{line}: {name} reads {', '.join(rels)} through no "
                           "scope helper")

        # 3. a relationship alias names a relationship relation
        if path == renderer and name in HELPERS + ("pdb_scope_clause", "pdb_scope_edge_text"):
            continue
        for c in EDGE_CALL.finditer(body):
            args = [a.strip() for a in c.group(2).split(",")]
            alias = args[-2] if len(args) >= 2 else ""
            cline = src.count("\n", 0, m.start(2) + c.start()) + 1
            lit = re.fullmatch(r'"([A-Za-z_]\w*)"', alias)
            if lit:
                # the alias's nearest definition before the call, else the
                # first after it (a clause written before its FROM)
                a = lit.group(1)
                named = re.compile(r"\b(?:FROM|JOIN|UPDATE)\s+(?:plexaridb\.)?([A-Za-z_]\w*)"
                                   r"(?=(?:\s+(?:AS\s+)?([A-Za-z_]\w*))?)", re.I)
                before = " ".join(LIT.findall(body[:c.start()]))
                after = " ".join(LIT.findall(body[c.start():]))
                def names(text):
                    out = []
                    for r, al in named.findall(text):
                        al = "" if al.upper() in KEYWORDS else al
                        if al == a or (not al and r == a):
                            out.append(r)
                    return out
                hits = names(before) or names(after)[:1]
                if hits and hits[-1] in RELS:
                    continue
            key = f"{path}:{name}:{alias}"
            if key in ALIASES_EXEMPT:
                used_aliases.add(key)
                continue
            bad.append(f"{path}:{cline}: {name} hands alias {alias} to {c.group(1)} as a "
                       "relationship, and it is not traced to pdb_edges, "
                       "pdb_edges_undirected or pdb_edges_topology")

if not render_seen:
    bad.append(f"{renderer}: scope_edge_ends_condition is missing or no longer writes the "
               "guard (for GetUserId()) and the end function")
for h in HELPERS:
    if h not in helpers_seen:
        bad.append(f"{renderer}: the scope helper {h} is missing -- has it moved?")
for k in sorted(set(READERS_EXEMPT) - used_readers):
    bad.append(f"READERS_EXEMPT lists {k}, which no longer reads relationships "
               "outside the helpers: remove it")
for k in sorted(set(ALIASES_EXEMPT) - used_aliases):
    bad.append(f"ALIASES_EXEMPT lists {k}, which matches no site: remove it")

if bad:
    print("check-scope-edge-ends: FAIL -- a relationship read can admit a "
          "relationship whose end the caller cannot see")
    for b in bad:
        print("  " + b)
    print("Read relationships through pdb_scope_join, pdb_scope_clause or "
          "pdb_scope_clause_param (or the Cypher wrappers), or list the site "
          "with its reason.")
    sys.exit(1)
print(f"check-scope-edge-ends: OK -- one rendering, {len(HELPERS)} helpers write it, "
      f"{len(READERS_EXEMPT)} readers and {len(ALIASES_EXEMPT)} aliases exempt "
      "(SQL bodies: check-sql-edge-scope.sh)")
PY
