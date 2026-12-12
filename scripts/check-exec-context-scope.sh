#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-exec-context-scope.sh — every execution context carries the
# session's scope, read in one place, and every cache whose contents
# depend on the scope keys on it.
#
# THE CLASS
#
# The scoping settings (plexaridb.tenant_id, allowed_labels,
# allowed_edge_types, acl_node_predicate, acl_edge_predicate,
# acl_traversal_mode, the current graph) restrict
# what a statement reads and writes, and plexaridb.allowed_operations
# what it may write.  An entry point that builds its execution context by
# hand and never reads them runs with no scope: a profiled SET through
# pdb_cypher_profile (REST /cypher/profile) would write every tenant's
# nodes, and would run writes a read-only session is refused.  A plan
# cache that keys only on whether a filter is present, and inlines the
# filter's value, serves a session that changed its tenant the previous
# tenant's filter.  So every context is built through one initializer
# that reads the scope in one place, every context field is classified
# as scope or not, and every cache that depends on the scope keys on it.
#
# WHAT IT FLAGS
#
# - a CypherExecContext field (cypher_exec.h) whose declaration line
#   carries neither a SCOPE nor a NOT_SCOPE annotation, or a known scoping
#   field not annotated SCOPE;
# - a write to a SCOPE field outside cypher_exec_scope_read (cypher_exec.c),
#   but exec_use_graph switching ctx->graph_id for USE and
#   cypher_exec_restore putting back the graph a failed batch's USE left;
# - a CypherExecContext built without cypher_exec_context_init: a local
#   whose function never initializes it, a palloc of one, a memset of one
#   or a sizeof(CypherExecContext) outside the initializer;
# - a scoping setting read under src/query outside cypher_exec_scope_read,
#   cypher_exec_scope_key and cypher_exec_scope_settings_set (the
#   check for a function that runs without a context).  Also allowed:
#   the traversal mode read in pdb_engine_scope_set; the tenant read in
#   cypher_exec_scope_tenant_now, for MERGE's lock, where no context
#   exists or the statement's tenant is checked again; and the
#   restricted-session test, which asks only whether a setting differs
#   from its default.  It also flags a scoping setting that the first two
#   functions do not read, a visibility setting the third misses (the
#   fingerprint hashes the current graph's name, the reader resolves its
#   id), and a fingerprint that does not hash the effective role
#   (GetUserId), since a pooled backend serves successive roles;
# - plexaridb.allowed_operations read outside cypher_allowed_operations (its
#   one parser, which the statement check and the function policy share),
#   cypher_check_allowed_operations not reading it through that parser, or
#   cypher_exec_statement not calling the check before cypher_exec_plan;
# - the expand plan cache's shape key or the Cypher plan cache's entry
#   not keyed on the scope fingerprint (scope_fp), or a plan cache lookup
#   not matching on it.
#
# Exit 0 when clean, 1 with the offending lines otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import os, re, sys

H = "src/query/cypher/cypher_exec.h"
X = "src/query/cypher/cypher_exec.c"
T = "src/query/cypher/cypher_exec_traverse.c"
Q = "src/query/cypher/cypher_query.c"

SCOPE_FIELDS = ["graph_id", "allowed_labels", "allowed_label_count",
                "allowed_edge_types", "allowed_edge_type_count",
                "acl_node_predicate", "acl_edge_predicate",
                "acl_traversal_mode",
                "scope_fingerprint"]
SETTINGS = ["plexaridb_allowed_labels", "plexaridb_allowed_edge_types",
            "plexaridb_tenant_id", "plexaridb_acl_node_predicate",
            "plexaridb_acl_edge_predicate", "plexaridb_acl_traversal_mode"]

def strip_comments(text):
    """Comments and string/char literal contents blanked, offsets kept."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(c + " " * max(j - i - 2, 0) + (c if j - i >= 2 else ""))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)

def functions(text):
    out = []
    for m in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)\(", text, re.M):
        brace = text.find("{", m.end())
        semi = text.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue
        depth = 0
        for j in range(brace, len(text)):
            if text[j] == "{":
                depth += 1
            elif text[j] == "}":
                depth -= 1
                if depth == 0:
                    out.append((m.group(1), brace, j + 1))
                    break
    return out

def owner(funcs, pos):
    for name, s, e in funcs:
        if s <= pos < e:
            return name
    return None

def line_of(text, pos):
    return text.count("\n", 0, pos) + 1

def body(path, name):
    t = sources.get(path, "")
    for n, s, e in functions(t):
        if n == name:
            return t[s:e]
    return None

bad = []
sources = {}
for root, _, files in os.walk("src"):
    for f in files:
        if f.endswith(".c"):
            p = os.path.join(root, f)
            sources[p] = strip_comments(open(p, encoding="utf-8",
                                             errors="replace").read())

# 1. Every field classified.
hdr = open(H, encoding="utf-8").read()
m = re.search(r"typedef struct CypherExecContext\s*\{(.*?)\}\s*CypherExecContext;",
              hdr, re.S)
if not m:
    bad.append(f"{H}: CypherExecContext not found")
else:
    in_comment = False
    classified = {}
    for raw in m.group(1).split("\n"):
        line = raw
        code = ""
        comment = ""
        i = 0
        while i < len(line):
            if in_comment:
                end = line.find("*/", i)
                if end < 0:
                    comment += line[i:]
                    i = len(line)
                else:
                    comment += line[i:end]
                    i = end + 2
                    in_comment = False
            else:
                start = line.find("/*", i)
                if start < 0:
                    code += line[i:]
                    i = len(line)
                else:
                    code += line[i:start]
                    i = start + 2
                    in_comment = True
        code = code.strip()
        if not code or code.startswith("#") or not code.endswith(";"):
            continue
        fm = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*(\[[^\]]*\])?\s*;$", code)
        if not fm:
            continue
        field = fm.group(1)
        if "NOT_SCOPE" in comment:
            classified[field] = "NOT_SCOPE"
        elif re.search(r"\bSCOPE\b", comment):
            classified[field] = "SCOPE"
        else:
            bad.append(f"{H}: CypherExecContext.{field} carries neither SCOPE "
                       f"nor NOT_SCOPE on its declaration line")
    for f in SCOPE_FIELDS:
        if classified.get(f) != "SCOPE":
            bad.append(f"{H}: CypherExecContext.{f} is a scoping field but "
                       f"not annotated SCOPE")
    scope_fields = sorted(set(SCOPE_FIELDS) |
                          {f for f, c in classified.items() if c == "SCOPE"})

    # 2. SCOPE fields written only by the scope reader.
    for path, text in sources.items():
        funcs = functions(text)
        for f in scope_fields:
            if f == "graph_id":
                pat = r"\b\w*ctx\w*\s*(->|\.)\s*graph_id\s*(=(?!=)|\+=|-=|\+\+|--)"
            else:
                pat = r"(->|\.)\s*" + f + r"\s*(=(?!=)|\+=|-=|\+\+|--)"
            for w in re.finditer(pat, text):
                who = owner(funcs, w.start())
                if path == X and who == "cypher_exec_scope_read":
                    continue
                if path == X and who == "exec_use_graph" and f == "graph_id":
                    continue
                # a failed batch puts back the graph a USE in it switched to
                if path == X and who == "cypher_exec_restore" and f == "graph_id":
                    continue
                bad.append(f"{path}:{line_of(text, w.start())}: SCOPE field "
                           f"{f} written in {who or 'file scope'}; only "
                           f"cypher_exec_scope_read sets the scope")

# 3. Contexts built only through the initializer.
for path, text in sources.items():
    funcs = functions(text)
    for d in re.finditer(r"\bCypherExecContext\s+([A-Za-z_]\w*)\s*(;|=|\[)", text):
        name = d.group(1)
        who = owner(funcs, d.start())
        fb = next((text[s:e] for n, s, e in funcs if n == who), "")
        if not re.search(r"cypher_exec_context_init\(\s*&\s*" + name + r"\b", fb):
            bad.append(f"{path}:{line_of(text, d.start())}: CypherExecContext "
                       f"{name} in {who or 'file scope'} is not built by "
                       f"cypher_exec_context_init")
        for ms in re.finditer(r"memset\(\s*(&\s*)?" + name + r"\s*,", fb):
            bad.append(f"{path}: {who} memsets its CypherExecContext {name}; "
                       f"cypher_exec_context_init builds it")
    for s in re.finditer(r"sizeof\(\s*CypherExecContext\s*\)", text):
        if not (path == X and owner(funcs, s.start()) == "cypher_exec_context_init"):
            bad.append(f"{path}:{line_of(text, s.start())}: "
                       f"sizeof(CypherExecContext) outside the initializer "
                       f"(a context allocated or cleared by hand)")

init = body(X, "cypher_exec_context_init") or ""
if not re.search(r"memset\(\s*ctx\s*,\s*0\s*,\s*sizeof\(\s*\*ctx\s*\)\s*\)", init) \
        or "cypher_exec_scope_read(ctx)" not in init:
    bad.append(f"{X}: cypher_exec_context_init does not zero the context and "
               f"read the scope into it")

# 4. The settings: read by the scope reader and the fingerprint, nowhere
#    else in src/query.
reader = body(X, "cypher_exec_scope_read") or ""
fpbody = body(X, "cypher_exec_scope_key") or ""
if not reader:
    bad.append(f"{X}: cypher_exec_scope_read not found")
if not fpbody:
    bad.append(f"{X}: cypher_exec_scope_key not found")
for g in SETTINGS:
    if not re.search(r"\b" + g + r"\b", reader):
        bad.append(f"{X}: cypher_exec_scope_read does not read {g}")
    if not re.search(r"\b" + g + r"\b", fpbody):
        bad.append(f"{X}: cypher_exec_scope_key does not hold {g}")
if "get_current_graph_id()" not in reader:
    bad.append(f"{X}: cypher_exec_scope_read does not resolve the graph")
if not re.search(r"\bplexaridb_current_graph\b", fpbody):
    bad.append(f"{X}: cypher_exec_scope_key does not hold the graph")
hf = body(X, "scope_key_field") or ""
if "strlen(" not in hf or "0xff" in hf:
    bad.append(f"{X}: scope_key_field does not length-prefix each field (a "
               f"separator byte can occur inside a value in some encodings)")
if "GetUserId()" not in fpbody:
    bad.append(f"{X}: cypher_exec_scope_key does not hold the "
               f"effective role (a pooled backend serves roles in turn)")
setbody = body(X, "cypher_exec_scope_settings_set") or ""
for g in SETTINGS:
    if g != "plexaridb_acl_traversal_mode" and not re.search(r"\b" + g + r"\b", setbody):
        bad.append(f"{X}: cypher_exec_scope_settings_set does not read {g}")
if not re.search(r"\bctx->scope_key\s*=\s*cypher_exec_scope_key\s*\(\s*&ctx->scope_fingerprint\s*\)", reader):
    bad.append(f"{X}: cypher_exec_scope_read does not store the fingerprint")
for path, text in sources.items():
    if not path.startswith("src/query/"):
        continue
    funcs = functions(text)
    for g in SETTINGS:
        for r in re.finditer(r"\b" + g + r"\b", text):
            who = owner(funcs, r.start())
            if who is None and path == X:
                continue        # the extern declarations
            if path == X and who in ("cypher_exec_scope_read",
                                     "cypher_exec_scope_key",
                                     "cypher_exec_scope_settings_set"):
                continue
            if (path == X and who == "pdb_engine_scope_set" and
                    g == "plexaridb_acl_traversal_mode"):
                continue
            if (path == X and who == "cypher_exec_scope_tenant_now" and
                    g == "plexaridb_tenant_id"):
                continue
            bad.append(f"{path}:{line_of(text, r.start())}: {g} read in "
                       f"{who or 'file scope'}; the scope is read by "
                       f"cypher_exec_scope_read only")

# 5. allowed_operations: one parser, one statement check, run first by
#    cypher_exec_statement.
for path, text in sources.items():
    if not path.startswith("src/query/"):
        continue
    funcs = functions(text)
    for r in re.finditer(r"\bplexaridb_allowed_operations\b", text):
        who = owner(funcs, r.start())
        if path == X and who == "cypher_allowed_operations":
            continue
        if who is None:
            continue            # an extern declaration
        bad.append(f"{path}:{line_of(text, r.start())}: "
                   f"plexaridb_allowed_operations read in {who}; "
                   f"cypher_allowed_operations is its parser")
if "cypher_allowed_operations(" not in (body(X, "cypher_check_allowed_operations") or ""):
    bad.append(f"{X}: cypher_check_allowed_operations does not read the setting "
               f"through cypher_allowed_operations")
stmt = body(X, "cypher_exec_statement") or ""
ci = stmt.find("cypher_check_allowed_operations(plan)")
ei = stmt.find("cypher_exec_plan(")
if ci < 0 or ei < 0 or ci > ei:
    bad.append(f"{X}: cypher_exec_statement does not run "
               f"cypher_check_allowed_operations before the plan")

# 6. The scope-dependent caches key on the fingerprint.
tr = sources.get(T, "")
km = re.search(r"typedef struct ExpandPlanShapeKey\s*\{(.*?)\}\s*ExpandPlanShapeKey;",
               tr, re.S)
if not km or not re.search(r"\buint64\s+scope_fp\s*;", km.group(1)):
    bad.append(f"{T}: ExpandPlanShapeKey has no scope_fp")
bk = body(T, "build_expand_shape_key") or ""
if not re.search(r"key->scope_fp\s*=\s*ctx->scope_fingerprint", bk):
    bad.append(f"{T}: build_expand_shape_key does not key on "
               f"ctx->scope_fingerprint")
qt = sources.get(Q, "")
em = re.search(r"typedef struct CypherPlanCacheEntry\s*\{(.*?)\}\s*CypherPlanCacheEntry;",
               qt, re.S)
if not em or not re.search(r"\buint64\s+scope_fp\s*;", em.group(1)):
    bad.append(f"{Q}: CypherPlanCacheEntry has no scope_fp")
for fn in ("cypher_cache_lookup", "cypher_cache_lookup_structural"):
    b = body(Q, fn) or ""
    if not re.search(r"\.scope_fp\s*==\s*scope_fp", b):
        bad.append(f"{Q}: {fn} does not match on the scope fingerprint")
if not re.search(r"entry->scope_fp\s*=\s*scope_fp", body(Q, "cypher_cache_store") or ""):
    bad.append(f"{Q}: cypher_cache_store does not record the scope fingerprint")

if bad:
    print("check-exec-context-scope: an execution context may run without "
          "the session's scope:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-exec-context-scope: OK (every context is built by "
      "cypher_exec_context_init; the scope is read once and keys the caches)")
PY
