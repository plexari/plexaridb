#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-exec-restore.sh -- a caught error leaves the executor as the normal
# exit would have.
#
# THE CLASS
#
# CALL { } IN TRANSACTIONS ... ON ERROR CONTINUE rolls a failed batch back
# and carries on with the statement.  Its PG_CATCH, like any catch that
# goes on after an error, must undo what the unwound frames left behind:
# - An error copied while the error's own memory context is current
#   lives in that context; the flush resets it, and freeing the copy
#   afterwards corrupts the allocator until a later error crashes the
#   backend.
# - A context field that points at a local of the unwound frame (such
#   as ctx->foreach_feed_rs) is read by a later clause after the frame
#   is gone.
# - Whatever the unwound frames changed stays changed unless restored:
#   the variable table, the deleted set (a rolled-back delete would stay
#   deleted), the counters, the plan hand-offs, a USE's graph, the error
#   breadcrumbs, and the function and window context statics, which
#   would point at a frame that is gone.
# A catch that swallows an SPI error without a subtransaction, or flushes
# the error from inside its memory, has the same hazards.
#
# THE RULE (src/query/**/*.c)
#
# 1. A PG_CATCH that copies or flushes the error first leaves the error's
#    memory (MemoryContextSwitchTo before CopyErrorData / FlushErrorState).
# 2. A catch that may swallow the error (it does not end by re-throwing)
#    around SPI or executor code runs that code in a subtransaction it
#    rolls back: BeginInternalSubTransaction before the PG_TRY and
#    RollbackAndReleaseCurrentSubTransaction in the catch.
# 3. One around executor code (cypher_exec_plan, cypher_eval_expr) also
#    saves the executor's state before the PG_TRY (cypher_exec_save) and
#    restores it in the catch (cypher_exec_restore).
# 4. A context field or a file-static saved before a PG_TRY and assigned
#    inside it is assigned again in its PG_CATCH or PG_FINALLY (or the
#    catch calls cypher_exec_restore).
# 5. No context field is set to the address of a stack local
#    (ctx->x = &local): a reader left holding it after a caught error
#    would read a dead frame.  Allocate it.
# 6. Every NOT_SCOPE field of CypherExecContext is saved and restored by
#    cypher_exec_save / cypher_exec_restore, or listed below as living for
#    the whole statement, with the reason.
# 7. cypher_exec_statement restores the function and window context
#    statics in its PG_FINALLY.
# A listed entry that no longer applies fails as stale.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

H = "src/query/cypher/cypher_exec.h"
X = "src/query/cypher/cypher_exec.c"

# NOT_SCOPE fields that live for the whole statement: a caught error in
# part of it leaves them as they should be.
STATEMENT_LIVED = {
    "params": "the statement's parameters",
    "params_null": "the statement's parameters",
    "exec_ctx": "the statement's memory",
    "profiling": "set once for the statement",
    "reads_only": "set once for the statement, from its plan",
    "profile_root": "the statement's profile tree; profile_current is restored",
    "filter_scan_gen": "a generation that only grows: rewound, it would revive stale memos",
    "lm_marker": "drawn once per statement",
    "error_stack": "the breadcrumbs past error_stack_depth, which is restored",
    "acl_hidden_edges": "the audit's hidden ids this statement: a relationship a failed batch met was met",
    "acl_count_capped": "the audit's count is a lower bound for the statement",
    "written_node_ids": "the buffer; written_node_count, saved and restored, says how much is live",
    "written_node_alloc": "the buffer's size",
    "written_edge_ids": "the buffer; written_edge_count, saved and restored, says how much is live",
    "written_edge_alloc": "the buffer's size",
    "created_edge_ids": "the buffer; created_edge_count, saved and restored, says how much is live",
    "created_edge_alloc": "the buffer's size",
}

bad = []


def strip(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    s = re.sub(r'"(?:[^"\\\n]|\\.)*"', '""', s)
    s = re.sub(r"'(?:[^'\\\n]|\\.)'", "''", s)
    return s


def functions(t):
    out = []
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end(), 1
        while i < len(t) and depth:
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        out.append((m.group(1), m.start(), i))
    return out


def owner(funcs, pos):
    for n, s, e in funcs:
        if s <= pos < e:
            return n, s, e
    return None, 0, 0


def blocks(t):
    """(try_start, try_body, kind, handler_body, end) for every PG_TRY, nested included."""
    toks = list(re.finditer(r"\bPG_(TRY|CATCH|FINALLY|END_TRY)\s*\(\s*\)", t))
    stack, out = [], []
    for k in toks:
        if k.group(1) == "TRY":
            stack.append([k.start(), k.end(), None, None])
        elif k.group(1) in ("CATCH", "FINALLY"):
            stack[-1][2] = k.group(1)
            stack[-1][3] = (k.start(), k.end())
        else:
            b = stack.pop()
            out.append((b[0], t[b[1]:b[3][0]], b[2], t[b[3][1]:k.start()], k.end()))
    return out


def ends_rethrowing(handler):
    body = handler.strip()
    if body.startswith("{") and body.endswith("}"):
        body = body[1:-1].strip()
    stmts = [s for s in re.split(r";", body) if s.strip()]
    return bool(stmts) and re.search(r"^\s*(PG_RE_THROW\s*\(\s*\)|ReThrowError\s*\()", stmts[-1]) \
        and not re.search(r"\b(if|else|switch)\b", body)


EXEC = re.compile(r"\b(cypher_exec_plan|cypher_eval_expr|cypher_exec_statement)\s*\(")
SPI = re.compile(r"\bSPI_(connect|execute\w*|prepare\w*)\s*\(")

files = subprocess.run(["git", "ls-files", "src/query/*.c"], capture_output=True,
                       text=True, check=True).stdout.split()
for path in files:
    t = strip(open(path).read())
    funcs = functions(t)
    statics = set(re.findall(r"^static\s+[^(;=]*?\b(\w+)\s*(?:=[^;]*)?;", t, re.M))
    line = lambda pos: t.count("\n", 0, pos) + 1
    for start, body, kind, handler, end in blocks(t):
        fname, fs, fe = owner(funcs, start)
        where = f"{path}:{line(start)} ({fname})"
        before = t[fs:start]
        # 1
        if kind == "CATCH":
            first = re.search(r"\b(CopyErrorData|FlushErrorState)\s*\(", handler)
            if first and not re.search(r"\bMemoryContextSwitchTo\s*\(", handler[:first.start()]):
                bad.append(f"{where}: the catch calls {first.group(1)} from inside the error's "
                           "memory; switch out of it first")
        swallows = kind == "CATCH" and not ends_rethrowing(handler)
        # 2, 3
        if swallows and (SPI.search(body) or EXEC.search(body)):
            if not re.search(r"\bBeginInternalSubTransaction\s*\(", before) or \
                    not re.search(r"\bRollbackAndReleaseCurrentSubTransaction\s*\(", handler):
                bad.append(f"{where}: the catch may swallow an error from SPI or the executor "
                           "without rolling back a subtransaction begun before the PG_TRY")
        if swallows and EXEC.search(body):
            if not re.search(r"\bcypher_exec_save\s*\(", before) or \
                    not re.search(r"\bcypher_exec_restore\s*\(", handler):
                bad.append(f"{where}: the catch may swallow an executor error without "
                           "cypher_exec_save before the PG_TRY and cypher_exec_restore in the catch")
        # 4
        for f in set(re.findall(r"=\s*ctx->(\w+)\s*;", before)):
            if re.search(r"\bctx->" + f + r"\s*=(?!=)", body) and \
                    not re.search(r"\bctx->" + f + r"\s*=(?!=)", handler) and \
                    not re.search(r"\bcypher_exec_restore\s*\(", handler):
                bad.append(f"{where}: ctx->{f} is saved before the PG_TRY and changed in it, "
                           f"but its PG_{kind} does not restore it")
        for v in statics:
            if re.search(r"=\s*" + v + r"\s*;", before) and \
                    re.search(r"(?<![\w>.])" + v + r"\s*=(?!=)", body) and \
                    not re.search(r"(?<![\w>.])" + v + r"\s*=(?!=)", handler):
                bad.append(f"{where}: the static {v} is saved before the PG_TRY and changed "
                           f"in it, but its PG_{kind} does not restore it")
    # 5
    for m in re.finditer(r"\bctx->(\w+)\s*=\s*&(\w+)\s*;", t):
        fname, fs, fe = owner(funcs, m.start())
        local = m.group(2)
        if re.search(r"\b[A-Za-z_]\w*\s+" + local + r"\s*(;|=|,|\[)", t[fs:m.start()]) and \
                not re.search(r"\*\s*" + local + r"\b", t[fs:m.start()]):
            bad.append(f"{path}:{line(m.start())} ({fname}): ctx->{m.group(1)} is set to the "
                       f"address of the stack local {local}; allocate it")

# 6
hdr = open(H).read()
m = re.search(r"typedef struct CypherExecContext\s*\{(.*?)\}\s*CypherExecContext;", hdr, re.S)
fields = []
for raw in (m.group(1) if m else "").split("\n"):
    code = raw.split("/*")[0].strip()
    if not code.endswith(";") or "NOT_SCOPE" not in raw:
        continue
    fm = re.search(r"([A-Za-z_]\w*)\s*(\[[^\]]*\])?\s*;$", code)
    if fm:
        fields.append(fm.group(1))
xt = strip(open(X).read())
xf = {n: xt[s:e] for n, s, e in functions(xt)}
save, restore = xf.get("cypher_exec_save", ""), xf.get("cypher_exec_restore", "")
if not save or not restore:
    bad.append(f"{X}: cypher_exec_save / cypher_exec_restore not found")
for f in fields:
    in_save = re.search(r"\bctx->" + f + r"\b", save)
    in_restore = re.search(r"\bctx->" + f + r"\b", restore)
    if f in STATEMENT_LIVED:
        if in_save or in_restore:
            bad.append(f"scripts/check-exec-restore.sh: {f} is listed as statement-lived but "
                       "cypher_exec_save/restore handle it (stale entry)")
        continue
    if not (in_save and in_restore):
        bad.append(f"{H}: CypherExecContext.{f} is neither saved and restored by "
                   "cypher_exec_save/cypher_exec_restore nor listed as statement-lived")
for f in sorted(set(STATEMENT_LIVED) - set(fields)):
    bad.append(f"scripts/check-exec-restore.sh: {f} is listed but is no NOT_SCOPE field (stale entry)")

# 7
stmt = xf.get("cypher_exec_statement", "")
fin = stmt[stmt.find("PG_FINALLY"):] if "PG_FINALLY" in stmt else ""
for setter in ("cypher_set_current_func_context", "cypher_set_window_context"):
    if setter + "(" not in fin:
        bad.append(f"{X}: cypher_exec_statement's PG_FINALLY does not restore {setter}")

if bad:
    print("check-exec-restore: a caught error can leave the executor as the error left it:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-exec-restore: OK ({len(fields)} context fields classified)")
PY
