#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-query-statics.sh -- a file-scope pointer in the Cypher engine says
# how an error leaves it.
#
# THE CLASS
#
# The planner and executor hand state to a callee through file-scope
# statics: a conjunct a walk ignores, the batch a predicate reads, the
# names a nested planning imports.  One set around a call and cleared after
# it stays set when the call raises (an error, a cancel, a stack-depth
# check), pointing into memory freed with the failed statement.  The next
# statement in the session that reads it reads freed memory, or answers
# with the failed statement's state.
#
# THE RULE (every C file under src/query)
#
# Every file-scope static that holds a pointer is listed below with its
# class.  That is a pointer of any type (a struct pointer, a char pointer),
# each declarator of a line that declares several, an array of pointers,
# and a struct variable whose members include a pointer.  A pointer
# declared "* const" cannot be reassigned and is not listed.  The classes:
#
#   restored  every function that sets it to a value (not NULL) restores
#             it in a PG_FINALLY block of its own, and the value restored
#             is a local that function copied from the static before
#             setting it; or, for one set through a setter (the entry
#             names "setter/getter"), every PG_FINALLY that calls the
#             setter passes a local copied from the getter in that
#             function;
#   taken     it is a one-shot setting, and the function named in the
#             entry copies it into a local and clears it before any call
#             that can raise;
#   constant  a table of pointers no function assigns to, whole or by
#             element;
#   owned     a long-lived structure (a cache, a memo, a table) whose
#             memory is TopMemoryContext's or a transaction's and whose
#             reset is its own, or a pointer only ever at a string
#             literal; a dangling read cannot happen;
#   window    read only inside the call that sets it, which sets it
#             first; a value an error leaves is overwritten before any
#             read.
#
# A new static pointer fails until it is classified.  Restored, taken and
# constant are checked here; owned and window are checked by a reader.
# KNOWN LIMITS: scalars (a count, a flag) are not listed, though a stale
# one can mislead too; a static of a named struct or typedef type whose
# members are pointers is not seen (its type is declared elsewhere), nor
# is a function pointer; a function that sets the static through a
# pointer to it is not seen.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, re, sys

R = "restored"
T = "taken"
C = "constant"
O = "owned"
W = "window"
MANIFEST = {
    "cypher_merge_lock.c:merge_creators": (O, "the shared-memory table of MERGE creators, attached once"),
    "cypher_merge_lock.c:merge_pending": (O, "TopTransactionContext array, cleared by the transaction and subtransaction callbacks"),
    "cypher_merge_lock.c:merge_restart_watch": (O, "TopTransactionContext array of xids, allocated after the transaction callback that clears it is registered; a subtransaction's end leaves it valid"),
    "cypher_exec_helpers.c:pushed_where_row": (R, None),
    "cypher_exec_helpers.c:pushed_where_ctx": (R, None),
    "cypher_analyze.c:g_analyze_outer_hidden": (T, "cypher_analyze"),
    "cypher_exec_mutate.c:kept_text_plans": (O, "a cache of kept SPI plans"),
    "cypher_expr.c:pattern_comp_memo": (O, "a memo hash table in its own long-lived context"),
    "cypher_exec_agg.c:deg_ord_agg": (W, "read by the sort comparator only, inside the qsort its setter runs"),
    "cypher_exec_agg.c:agg_touched_idx": (O, "TopMemoryContext set reloaded by every tier's gate"),
    "cypher_exec_agg.c:agg_etouched_idx": (O, "TopMemoryContext set reloaded by every tier's gate"),
    "cypher_exec_agg.c:w103_sort_agg": (W, "read by the sort comparator only, inside the qsort its setter runs"),
    "cypher_exec.c:cypher_running_ctx": (R, None),
    "cypher_exec.c:cypher_running_plan": (R, None),
    "cypher_exec.c:scan_anchor_plans": (O, "a cache of kept SPI plans"),
    "cypher_query.c:cypher_plan_cache": (O, "the plan cache, TopMemoryContext, reset by its own clear"),
    "cypher_exec_traverse.c:spi_plan_expand_typed_cache": (O, "a cache of kept SPI plans"),
    "cypher_exec_traverse.c:multihop_plan_cache": (O, "a cache of kept SPI plans"),
    "cypher_exec_traverse.c:native_bound_rs": (R, None),
    "cypher_exec_traverse.c:native_bound_ctx": (R, None),
    "cypher_exec_traverse.c:expand_bound_top": (R, None),
    "cypher_exec_traverse.c:lw_touched_idx": (O, "TopMemoryContext set; the walk reads it only under a stale node epoch"),
    "cypher_exec_traverse.c:lw_filter": (R, None),
    "cypher_exec_traverse.c:lw_etouched_idx": (O, "TopMemoryContext set; the load is the walk's gate"),
    "cypher_exec_traverse.c:expand_plan_cache": (O, "a cache of kept SPI plans"),
    "cypher_exec_traverse.c:csr_topo_plans": (O, "a cache of kept SPI plans"),
    "cypher_exec_traverse.c:anchored_decline_memo": (O, "a memo hash table"),
    "cypher_exec_traverse.c:var_expand_fetch_plans": (O, "a cache of kept SPI plans"),
    "cypher_planner.c:g_edge_type_stats": (O, "TopMemoryContext statistics, replaced whole when reloaded"),
    "cypher_planner.c:g_import_context": (T, "cypher_plan_query"),
    "cypher_planner.c:plan_push_floor": (O, "cleared at every planning's entry (cypher_plan_query) before it is read"),
    "cypher_func.c:window_ctx": (R, "cypher_set_window_context/cypher_get_window_context"),
    "cypher_func.c:current_func_ctx": (R, "cypher_set_current_func_context/cypher_get_current_func_context"),
    "cypher_exec_agg.c:exec_agg_func_names": (C, None),
    "cypher_func.c:cypher_builtin_func_names": (C, None),
    "cypher_func.c:cypher_direct_funcs": (C, None),
    "cypher_func.c:point_systems": (C, None),
    "cypher_exec_traverse.c:latest_last": (O, "points only at string literals, which outlive every statement"),
    "cypher_planner.c:prop_key_collector": (W, "its pointers are read only while active is set; every use sets all its members first and clears active in PG_FINALLY"),
    "cypher_func.c:epoch_memo_val": (O, "a TopMemoryContext memo of the last value built"),
    "cypher_func.c:epoch_memo_tz": (O, "names a time zone the zone cache keeps for the backend's life"),
}

FUNC = re.compile(r"^(?:[A-Za-z_][\w]*[ \t\*]+)*(\w+)\s*\([^;{}]*\)\s*\{", re.M)
KEYWORDS = {"if", "for", "while", "switch", "return", "sizeof"}


def strip(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def split_top(text):
    """Split on the commas outside any parentheses, braces or brackets."""
    out, depth, cur = [], 0, []
    for ch in text:
        if ch in "({[":
            depth += 1
        elif ch in ")}]":
            depth -= 1
        if ch == "," and depth == 0:
            out.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    out.append("".join(cur))
    return out


def static_pointers(t):
    """Each file-scope static declarator that holds a pointer: (offset, name).
    t has its comments and string literals blanked."""
    for m in re.finditer(r"^static\b", t, re.M):
        i = m.end()
        depth, j = 0, i
        while j < len(t):
            c = t[j]
            if c in "({[":
                depth += 1
            elif c in ")}]":
                depth -= 1
            elif c == ";" and depth == 0:
                break
            j += 1
        text = t[i:j]
        lead = re.match(r"\s*(?:const\s+)?(?:struct|union)\s*\w*\s*\{", text)
        if lead:
            # an anonymous or inline struct: the declarators follow its body
            d, k = 0, lead.end() - 1
            while k < len(text):
                d += {"{": 1, "}": -1}.get(text[k], 0)
                if d == 0:
                    break
                k += 1
            members_hold_pointer = "*" in text[lead.end():k]
            decls = split_top(text[k + 1:])
        else:
            if "(" in text.split("=", 1)[0]:
                continue        # a function, a prototype or a function pointer
            tm = re.match(r"\s*(?:(?:const|volatile|struct|union|enum|unsigned|signed)\s+)*"
                          r"[A-Za-z_]\w*", text)
            if tm is None:
                continue
            members_hold_pointer = False
            decls = split_top(text[tm.end():])
        for d in decls:
            d0 = d.split("=", 1)[0]
            nm = re.search(r"([A-Za-z_]\w*)\s*(?:\[[^\]]*\]\s*)*$", d0.strip())
            if nm is None:
                continue
            if "*" not in d0 and not members_hold_pointer:
                continue
            if re.search(r"\*\s*const\b", d0):
                continue        # the pointer itself cannot be reassigned
            yield m.start(), nm.group(1)


def functions(t):
    for m in FUNC.finditer(t):
        if m.group(1) in KEYWORDS:
            continue
        i = m.end() - 1
        depth = 0
        for j in range(i, len(t)):
            if t[j] == "{":
                depth += 1
            elif t[j] == "}":
                depth -= 1
                if depth == 0:
                    yield m.group(1), t[i:j + 1]
                    break


def finally_blocks(body):
    for m in re.finditer(r"PG_FINALLY\s*\(\s*\)\s*;?\s*\{", body):
        i = m.end() - 1
        depth = 0
        for j in range(i, len(body)):
            if body[j] == "{":
                depth += 1
            elif body[j] == "}":
                depth -= 1
                if depth == 0:
                    yield body[i:j + 1]
                    break


files = sorted(glob.glob("src/query/**/*.c", recursive=True))
bad = []
seen = set()
texts = {}
for path in files:
    t = strip(open(path, encoding="utf-8", errors="replace").read())
    texts[path] = t
    lits = re.sub(r'"(?:\\.|[^"\\\n])*"', '""', t)
    base = path.rsplit("/", 1)[-1]
    for off, name in static_pointers(lits):
        key = f"{base}:{name}"
        seen.add(key)
        if key not in MANIFEST:
            line = t.count("\n", 0, off) + 1
            bad.append(f"{path}:{line}: the static pointer {name} is not classified in "
                       "scripts/check-query-statics.sh (restored, taken, owned or window)")

for key in sorted(set(MANIFEST) - seen):
    bad.append(f"{key}: listed in scripts/check-query-statics.sh but no longer a static pointer; "
               "take it off the list")

for key, (cls, arg) in sorted(MANIFEST.items()):
    if key not in seen:
        continue
    base, name = key.split(":")
    path = next(p for p in files if p.endswith("/" + base))
    t = texts[path]
    if cls == R:
        if arg is not None:
            setter, getter = arg.split("/")
            calls = 0
            for p2 in files:
                for fname, b in functions(texts[p2]):
                    for f in finally_blocks(b):
                        for c in re.finditer(re.escape(setter) + r"\s*\(\s*([^)]*?)\s*\)", f):
                            calls += 1
                            v = c.group(1)
                            if not (re.fullmatch(r"[A-Za-z_]\w*", v) and
                                    re.search(r"(?<![\w.>])" + re.escape(v) + r"\s*=\s*" +
                                              re.escape(getter) + r"\s*\(\s*\)", b)):
                                bad.append(f"{p2}: {fname} restores {name} through {setter}({v}), "
                                           f"not a local it copied from {getter}()")
            if calls == 0:
                bad.append(f"{path}: no PG_FINALLY in src/query calls {setter}, which sets {name}")
            continue
        assign = re.compile(r"(?<![\w.>])" + re.escape(name) + r"\s*=\s*(?!=)([^;]*);")
        for fname, body in functions(t):
            # the locals this function copied the static into
            copies = set(re.findall(r"(?<![\w.>])([A-Za-z_]\w*)\s*=\s*" + re.escape(name) +
                                    r"\s*;", body))
            fins = list(finally_blocks(body))
            fin_text = "".join(fins)
            sets = [a for a in assign.finditer(body)
                    if a.group(1).strip() != "NULL" and a.group(1).strip() not in copies]
            if not sets:
                continue
            restores = [a.group(1).strip() for f in fins for a in assign.finditer(f)]
            if not restores:
                bad.append(f"{path}: {fname} sets {name} and does not restore it in PG_FINALLY")
            elif not all(r in copies for r in restores):
                bad.append(f"{path}: {fname} restores {name} in PG_FINALLY to "
                           f"{', '.join(r for r in restores if r not in copies)}, not a local "
                           f"it copied from {name} before setting it")
    elif cls == T:
        reader = arg
        body = next((b for f, b in functions(t) if f == reader), None)
        if body is None:
            bad.append(f"{path}: {reader}, which takes {name}, is missing")
            continue
        ok = False
        for stmt in body[1:].split(";"):
            if re.search(r"(?<![\w.>])" + re.escape(name) + r"\s*=\s*(NULL|0)\s*$", stmt.strip()):
                ok = True
                break
            if re.search(r"\b(?!sizeof\b)[A-Za-z_]\w*\s*\(", stmt):
                break
        if not ok:
            bad.append(f"{path}: {reader} does not clear {name} before its first call "
                       "(a raise there leaves the one-shot setting for the next statement)")
    elif cls == C:
        for p2 in files:
            for a in re.finditer(r"(?<![\w.>])" + re.escape(name) +
                                 r"\s*(?:\[[^\]]*\]\s*)*(?:\.\w+\s*)?=(?!=)", texts[p2]):
                line = texts[p2].count("\n", 0, a.start()) + 1
                decl = texts[p2][texts[p2].rfind("\n", 0, a.start()) + 1:a.start()]
                if decl.startswith("static") or decl.startswith("}"):
                    continue    # its declaration's initializer
                bad.append(f"{p2}:{line}: {name} is listed constant but is assigned here")

for b in bad:
    print("check-query-statics: " + b)
if bad:
    sys.exit(1)
print(f"check-query-statics: OK ({len(seen)} static pointers in src/query, each classified)")
PY
